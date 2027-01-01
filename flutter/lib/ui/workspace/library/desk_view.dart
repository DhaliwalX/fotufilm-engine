// The library's desk: photographs lie on it as prints in straight rows. Everything on it is drawn at once (desk_brush.dart), only what is in view, so
// hundreds of prints cost no more to move than a few.
//
// Zooming goes from one of a few sizes to the next (DeskSize). Between two of them the one desk
// shrinks or grows into the other about the print under the pointer, which lies at the same place
// and size in both, while the prints around it change from the rows of the one into the rows of
// the other. What else changes on it, another folder's photos or the room at its sides, fades over;
// as a sidebar comes or goes, the rows as they were and as they will be fill what is left meanwhile.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../model/desk.dart';
import '../../../model/editor.dart';
import '../../../model/library_model.dart';
import '../../kit/kit.dart';
import '../../theme/theme.dart';
import '../picture.dart';
import 'desk_brush.dart';
import 'desk_pictures.dart';

class DeskView extends StatefulWidget {
  const DeskView({
    super.key,
    required this.library,
    required this.place,
    this.title,
    this.detail,
    this.photos = const [],
    this.sort = 'name',
    this.size = DeskSize.medium,
    this.onSize,
    this.selected = const {},
    this.focusKey,
    this.focusNode,
    this.onPress,
    this.onOpen,
    this.onClear,
    this.onMenu,
    this.onKey,
    this.width,
    this.sides = (0, 0),
    this.bottom = 24,
    this.empty,
  });

  final PhotoLibrary library;

  /// Which photos are on the desk; each place is found again as far down as it was left.
  final String place;

  /// How wide the desk is once its sides are at rest, which it is laid out for on the way; as wide
  /// as there is room for unless given.
  final double? width;

  /// The room taken from the desk at its left and right.
  final (double, double) sides;

  /// The folder's name, and what is said under it.
  final String? title, detail;
  final List<LibraryPhoto> photos;
  final String sort;
  final DeskSize size;

  /// The desk was zoomed; without it, it is not.
  final ValueChanged<DeskSize>? onSize;
  final Set<String> selected;
  final String? focusKey;
  final FocusNode? focusNode;
  final void Function(String key, {required bool range, required bool toggle})? onPress;
  final ValueChanged<String>? onOpen;

  /// A click on the desk itself.
  final VoidCallback? onClear;
  final void Function(String key, Offset position)? onMenu;
  final KeyEventResult Function(KeyEvent event)? onKey;

  /// The desk left free under the last print.
  final double bottom;
  final Widget? empty;

  @override
  State<DeskView> createState() => DeskViewState();
}

/// On the way from one size to the next: the desk as it was, where the held print lies in each,
/// and how many times larger it is in the new one.
class _Passage {
  _Passage(this.from, this.offset, this.start, this.end, this.growth, this.nominal);
  final DeskLayout from;
  final double offset;
  final Offset start, end;
  final double growth, nominal;
}

/// On the way from what was on the desk to what is: how it lay, and how far down the view the two
/// agree where their widths differ.
class _Turn {
  _Turn(this.from, this.offset, this.level);
  final DeskLayout from;
  final double offset, level;
}

class _Repaint extends ChangeNotifier {
  void tell() => notifyListeners();
}

class DeskViewState extends State<DeskView> with TickerProviderStateMixin {
  final _scroll = ScrollController();
  late final _pictures = DeskPictures(library);
  final _repaint = _Repaint();
  late DeskBrush _brush;
  final _content = GlobalKey(debugLabel: 'desk');

  PhotoLibrary get library => widget.library;
  double get _offset => _scroll.hasClients ? _scroll.position.pixels : 0;

  // ── Layout ──────────────────────────────────────────────────────────────────────────────

  DeskLayout? _layout;
  Object? _laidFrom;

  /// The one before it, which closing a sidebar again goes back to.
  (Object, DeskLayout)? _laidBefore;
  Size _viewport = Size.zero;
  int _shapes = 0;

  /// How far down each place was left, and where to go once the next is laid out.
  final Map<String, double> _left = {};
  double? _goTo;

  /// Whether the print the keyboard is at keeps its place in the view as the desk is laid out again
  /// for another width.
  bool _holds = false;

  DeskLayout get layout => _layout!;

  /// The desk at `size`, laid out again when anything on it changed.
  DeskLayout _lay(DeskSize size) {
    final w = widget;
    final from = (
      _viewport.width, size, w.photos, w.sort, w.title, w.detail, w.bottom, _shapes, //
    );
    if (_layout != null && from == _laidFrom) return _layout!;
    final before = _laidBefore;
    if (_layout case final layout?) _laidBefore = (_laidFrom!, layout);
    _laidFrom = from;
    if (before != null && before.$1 == from) return _layout = before.$2;
    return _layout = DeskLayout(
      width: _viewport.width,
      size: size,
      title: w.title,
      detail: w.detail,
      stretches: deskStretches(w.photos, w.sort, byYear: size.byYear),
      shapeOf: (photo) => library.shapes.of(photo.key),
      bottom: w.bottom,
    );
  }

  double _reach(DeskLayout layout) => math.max(0, layout.height - _viewport.height);

  void _jump(double offset, DeskLayout layout) {
    if (!_scroll.hasClients) return;
    // The scroll view learns the desk's new height as it is laid out, after this.
    _scroll.position.correctPixels(offset.clamp(0, _reach(layout)));
  }

  /// Lays the desk out for this frame, what is at its top staying there.
  DeskLayout _layOut(Size viewport) {
    final before = _layout;
    _viewport = viewport;
    final layout = _lay(widget.size);
    if (_goTo case final to?) {
      _goTo = null;
      _jump(to, layout);
    } else if (before != null && !identical(before, layout) && _passage == null) {
      final (first, end) = before.between(_offset, _offset + viewport.height);
      final at = _holds && widget.focusKey != null ? before.indexOf(widget.focusKey!) : null;
      for (final i in [
        if (at != null && at >= first && at < end) at,
        // The first in view, unless nothing is above it.
        if (_offset > 0) for (var i = first; i < end; i++) i,
      ]) {
        final now = layout.indexOf(before.photos[i].key);
        if (now == null) continue;
        _jump(_offset + layout.prints[now].top - before.prints[i].top, layout);
        break;
      }
    }
    _holds = false;
    if (!identical(before, layout)) _askSoon();
    return layout;
  }

  @override
  void initState() {
    super.initState();
    _scroll.addListener(_scrolled);
    _pictures.addListener(_pictured);
    library.shapes.addListener(_reshaped);
    for (final moving in [_way, _turning, _giving]) {
      moving.addListener(_repaint.tell);
    }
  }

  bool _ready = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_ready) _brush.dispose();
    _ready = true;
    _brush = DeskBrush(DeskColors.of(context), Palette.of(context).accent, editorText(context));
  }

  @override
  void didUpdateWidget(DeskView oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = oldWidget;
    if (old.place != widget.place || old.sides != widget.sides) {
      _landAtOnce();
      _holds = old.place == widget.place;
      if (_layout case final from? when !MediaQuery.disableAnimationsOf(context)) {
        // Turned back on the way, it goes on from there.
        final back = _turn != null && old.place == widget.place && _turn!.from == _laidBefore?.$2;
        final over = back ? 1 - _turning.value.clamp(0.0, 1.0) : 0.0;
        final held = _holds && widget.focusKey != null ? from.placeOf(widget.focusKey!) : null;
        final level = held == null ? 0.0 : held.center.dy - _offset;
        final turn = _turn = _Turn(from, _offset, level > 0 && level < _viewport.height ? level : 0);
        _turning.value = over;
        _turning.springTo(1, spring: Springs.smooth).whenComplete(() {
          if (_turn != turn) return;
          _turn = null;
          _askSoon();
          _repaint.tell();
        });
      }
    }
    if (old.place != widget.place) {
      _left[old.place] = _offset;
      _goTo = _left[widget.place] ?? 0;
      _hover(null);
    }
    if (old.focusKey != widget.focusKey && _keyboard) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _reveal());
    }
    if (!setEquals(old.selected, widget.selected)) _settle();
  }

  @override
  void dispose() {
    _wheelEnd?.cancel();
    _clickEnd?.cancel();
    library.shapes.removeListener(_reshaped);
    _pictures.dispose();
    _scroll.dispose();
    _way.dispose();
    _turning.dispose();
    _giving.dispose();
    _settling.dispose();
    _repaint.dispose();
    _brush.dispose();
    _cursor.dispose();
    super.dispose();
  }

  // ── Pictures ────────────────────────────────────────────────────────────────────────────

  bool _asking = false;

  void _askSoon() {
    if (_asking) return;
    _asking = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _asking = false;
      if (mounted) _ask();
    });
  }

  /// Asks for the pictures of what is in view, then of what is a little above and below it.
  void _ask() {
    final layout = _layout;
    if (layout == null || !library.open) return;
    final pixels = MediaQuery.devicePixelRatioOf(context);
    final wanted = <(LibraryPhoto, int)>[];
    void over(DeskLayout layout, double top, double bottom) {
      final edge = DeskPictures.edgeFor(layout.size.points * 1.5 * pixels);
      final (first, end) = layout.between(top, bottom);
      for (var i = first; i < end; i++) {
        wanted.add((layout.photos[i], edge));
      }
    }

    final top = _offset, bottom = top + _viewport.height;
    over(layout, top, bottom);
    for (final (from, offset) in [
      if (_passage case final passage?) (passage.from, passage.offset),
      if (_turn case final turn?) (turn.from, turn.offset),
    ]) {
      over(from, offset, offset + _viewport.height);
    }
    final inView = wanted.length;
    over(layout, bottom, bottom + _viewport.height * .7);
    over(layout, top - _viewport.height * .4, top);
    _pictures.want(wanted, inView: inView);
  }

  /// How many of the prints in view have a picture, or are known to have none, and how many there
  /// are.
  (int, int) get filled {
    final (first, end) = layout.between(_offset, _offset + _viewport.height);
    var there = 0;
    for (var i = first; i < end; i++) {
      final picture = _pictures[layout.photos[i].key];
      if (picture != null && (picture.image != null || picture.none)) there++;
    }
    return (there, end - first);
  }

  void _pictured() {
    _repaint.tell();
    if (_pictures.arriving.isNotEmpty) _settle();
  }

  bool _reshape = false;
  Duration _reshapedAt = Duration.zero;

  /// A print's shape was learnt: the desk is laid out again, a few times a second while many are.
  void _reshaped() {
    _reshape = true;
    _settle();
  }

  // ── Settling ────────────────────────────────────────────────────────────────────────────

  /// How far each print is lifted off the desk.
  final Map<String, double> _lifts = {};
  late final Ticker _settling = createTicker(_tick);
  Duration _last = Duration.zero;

  void _settle() {
    if (_settling.isActive) return;
    _last = Duration.zero;
    _reshapedAt = -const Duration(seconds: 1);
    _settling.start();
  }

  double _liftOf(String key) => widget.selected.contains(key) ? 1 : (key == _hovered ? .3 : 0);

  void _tick(Duration now) {
    final still = MediaQuery.disableAnimationsOf(context);
    final dt = math.min(.05, (now - _last).inMicroseconds / 1e6);
    _last = now;
    var moving = false;
    for (final key in {..._lifts.keys, ...widget.selected, ?_hovered}) {
      final target = _liftOf(key), at = _lifts[key] ?? 0;
      final next = still ? target : at + (target - at) * (1 - math.exp(-dt * 16));
      if ((next - target).abs() < .01) {
        target == 0 ? _lifts.remove(key) : _lifts[key] = target;
      } else {
        _lifts[key] = next;
        moving = true;
      }
    }
    for (final picture in _pictures.arriving.toList()) {
      picture.shown = still ? 1 : math.min(1, picture.shown + dt / .16);
      moving = true;
    }
    if (_reshape && _passage == null) {
      if (now - _reshapedAt >= const Duration(milliseconds: 90)) {
        _reshape = false;
        _reshapedAt = now;
        setState(() => _shapes++);
      } else {
        moving = true;
      }
    }
    _repaint.tell();
    if (!moving) _settling.stop();
  }

  // ── Scrolling and the pointer ───────────────────────────────────────────────────────────

  void _scrolled() {
    _repaint.tell();
    _askSoon();
    if (_pointer case final pointer?) _hover(pointer);
  }

  /// Where the pointer is in the view, and what is under it.
  Offset? _pointer;
  String? _hovered;
  bool _checkHovered = false;
  final _cursor = ValueNotifier<MouseCursor>(MouseCursor.defer);

  void _hover(Offset? pointer) {
    _pointer = pointer;
    final layout = _layout;
    final at = pointer == null ? null : pointer + Offset(0, _offset);
    final key = at == null ? null : layout?.at(at);
    final check = key != null && at != null && _onCheck(key, at);
    if (key == _hovered && check == _checkHovered) return;
    _hovered = key;
    _checkHovered = check;
    _cursor.value = check ? SystemMouseCursors.click : MouseCursor.defer;
    _settle();
  }

  bool _onCheck(String key, Offset at) {
    final layout = _layout!, i = layout.indexOf(key);
    return i != null &&
        !layout.size.far &&
        (at - DeskBrush.checkCentre(layout.prints[i], layout.size)).distance <= DeskBrush.checkReach;
  }

  void _down(PointerDownEvent event) {
    widget.focusNode?.requestFocus();
    if (_passage != null) return;
    final layout = _layout!, at = event.localPosition, key = layout.at(at);
    final keys = HardwareKeyboard.instance;
    if (event.buttons == kSecondaryButton ||
        (event.buttons == kPrimaryButton && keys.isControlPressed && !keys.isMetaPressed)) {
      if (key != null) widget.onMenu?.call(key, event.position);
      return;
    }
    if (event.buttons != kPrimaryButton) return;
    final plain = !keys.isShiftPressed && !keys.isMetaPressed && !keys.isControlPressed;
    if (_clicked case (final first, final there)
        when plain &&
            (event.position - there).distance < (event.kind == PointerDeviceKind.touch ? 30 : 8)) {
      _clicked = null;
      _opening = first;
      return;
    }
    if (key == null) {
      widget.onClear?.call();
    } else {
      if (plain && !_onCheck(key, at)) _click(key, event.position);
      widget.onPress?.call(key,
          range: keys.isShiftPressed,
          toggle: keys.isMetaPressed || keys.isControlPressed || _onCheck(key, at));
    }
  }

  /// The print clicked last and where, for as long as a second click there opens it. That is the
  /// print the first was on, even where the desk was laid out again between the two.
  (String, Offset)? _clicked;
  Timer? _clickEnd;
  static const _doubleClick = Duration(milliseconds: 500);

  /// The print a second click is on, until it is let go.
  String? _opening;

  void _click(String key, Offset at) {
    _clicked = (key, at);
    _clickEnd?.cancel();
    _clickEnd = Timer(_doubleClick, () => _clicked = null);
  }

  void _up(PointerUpEvent event) {
    final key = _opening;
    _opening = null;
    if (key != null) widget.onOpen?.call(key);
  }

  void _moved(PointerMoveEvent event) {
    // A touch that scrolls the desk opens nothing.
    if (event.localDelta.distance > 3) _opening = null;
  }

  // ── The keyboard ────────────────────────────────────────────────────────────────────────

  /// Whether the keyboard moved last, which shows its ring.
  bool _keyboard = false;

  /// Where an arrow key goes from the print the keyboard is at.
  String? stepped({int along = 0, int down = 0, bool page = false}) => _layout?.stepped(
      widget.focusKey, along: along, down: down, page: page ? _viewport.height * .8 : 0);

  void _reveal() {
    final layout = _layout, key = widget.focusKey;
    if (!mounted || layout == null || key == null || !_scroll.hasClients) return;
    final place = layout.placeOf(key);
    if (place == null) return;
    final top = _offset, bottom = top + _viewport.height - math.max(0, widget.bottom - 24);
    if (place.top - 48 < top) {
      _scroll.jumpTo((place.top - 48).clamp(0, _reach(layout)));
    } else if (place.bottom + 16 > bottom) {
      _scroll.jumpTo((top + place.bottom + 16 - bottom).clamp(0, _reach(layout)));
    }
  }

  // ── Zooming ─────────────────────────────────────────────────────────────────────────────

  _Passage? _passage;
  late final _way = AnimationController.unbounded(vsync: this);
  bool _forward = false;

  /// The pinch's scale where the size now shown was reached.
  double _reached = 1;

  /// How far the desk gives past its last size, and where it is held.
  late final _giving = AnimationController.unbounded(vsync: this, value: 1);
  Offset _held = Offset.zero;

  bool get _zooms => widget.onSize != null && widget.photos.isNotEmpty;

  void _beginZoom() {
    _landAtOnce();
    _reached = 1;
  }

  void _zoom(double scale, Offset point) {
    if (_layout == null) return;
    final local = math.max(.01, scale / _reached);
    final passage = _passage;
    if (passage == null) {
      if (math.log(local).abs() < .03) return;
      final next = widget.size.stepped(larger: local > 1);
      if (next != null) {
        _giving.value = 1;
        _depart(next, point);
        _zoom(scale, point);
      } else {
        _held = point;
        _giving.value = math.pow(local, .18).toDouble();
      }
      return;
    }
    final way = math.log(local) / math.log(passage.nominal);
    if (way >= 1) {
      _arrive(true);
      _reached *= passage.nominal;
    } else if (way < -.08) {
      _arrive(false);
    } else {
      _way.value = way.clamp(0, 1);
    }
  }

  /// `speed` is how fast the scale was changing, per second, as a part of it.
  void _endZoom(double scale, double speed) {
    final passage = _passage;
    if (passage == null) {
      if (_giving.value != 1) _giving.springTo(1);
      return;
    }
    final whole = math.log(passage.nominal);
    final way = math.log(math.max(.01, scale / _reached)) / whole;
    _finish(way + speed / whole * .12 > .5);
  }

  /// One size nearer or farther, for a key or a button.
  void step({required bool larger}) {
    if (!_zooms || _layout == null) return;
    _landAtOnce();
    final next = widget.size.stepped(larger: larger);
    if (next == null) return;
    _depart(next, _pointer ?? _viewport.center(Offset.zero));
    if (MediaQuery.disableAnimationsOf(context)) return _arrive(true);
    _way.value = 0;
    _finish(true);
  }

  void _depart(DeskSize next, Offset point) {
    final from = _layout!, offset = _offset;
    // The fingers of a pinch do not scroll the desk too.
    if (_scroll.hasClients) _scroll.jumpTo(offset);
    final at = point + Offset(0, offset);
    final item = from.nearest(at);
    final before = item == null ? null : from.placeOf(item);
    final layout = _lay(next);
    var start = point, end = point, growth = next.points / from.size.points;
    final after = item == null ? null : layout.placeOf(item);
    var to = offset * growth;
    if (before != null && after != null) {
      // The part of the print under the pointer.
      final u = ((at.dx - before.left) / before.width).clamp(0.0, 1.0);
      final v = ((at.dy - before.top) / before.height).clamp(0.0, 1.0);
      start = Offset(before.left + u * before.width, before.top + v * before.height - offset);
      final lies = Offset(after.left + u * after.width, after.top + v * after.height);
      to = (lies.dy - start.dy).clamp(0, _reach(layout));
      end = Offset(lies.dx, lies.dy - to);
      // A row can be a little taller or lower than its size asks, so the print's own growth is
      // what makes the two agree, unless a narrow window has held it back.
      final own = after.height / before.height;
      if (own / growth < 1.6 && growth / own < 1.6 && (own > 1) == (growth > 1)) growth = own;
    }
    _jump(to, layout);
    _turn = null;
    _passage = _Passage(from, offset, start, end, growth, next.points / from.size.points);
    widget.onSize!(next);
    _askSoon();
  }

  void _finish(bool forward) {
    _forward = forward;
    _way.springTo(forward ? 1 : 0).whenComplete(() => _arrive(forward));
  }

  /// Puts a desk still coming to rest where it was going.
  void _landAtOnce() {
    if (_passage == null) return;
    final settling = _way.isAnimating;
    _way.stop();
    _arrive(settling && _forward);
  }

  void _arrive(bool forward) {
    final passage = _passage;
    if (passage == null) return;
    _passage = null;
    if (!forward) {
      _goTo = passage.offset;
      widget.onSize!(passage.from.size);
    }
    _askSoon();
    _repaint.tell();
  }

  /// A trackpad's pinch.
  double? _pinched;
  double _pinchSpeed = 0;
  Duration _pinchedAt = Duration.zero;

  void _pinchStart(PointerPanZoomStartEvent event) => _pinched = null;

  void _pinch(PointerPanZoomUpdateEvent event) {
    if (!_zooms) return;
    final last = _pinched;
    if (last == null) {
      if ((event.scale - 1).abs() < .02) return;
      _beginZoom();
    } else {
      final dt = (event.timeStamp - _pinchedAt).inMicroseconds / 1e6;
      if (dt > 0) _pinchSpeed = math.log(event.scale / last) / dt;
    }
    _pinched = event.scale;
    _pinchedAt = event.timeStamp;
    _zoom(event.scale, event.localPosition);
  }

  void _pinchEnd(PointerPanZoomEndEvent event) {
    final scale = _pinched;
    if (scale == null) return;
    _pinched = null;
    // Fingers that rested before they were lifted leave no speed behind.
    final rested = event.timeStamp - _pinchedAt > const Duration(milliseconds: 80);
    _endZoom(scale, rested ? 0 : _pinchSpeed);
    _pinchSpeed = 0;
  }

  /// ⌘ or Ctrl with the wheel or two fingers: a turn of the wheel at a time.
  double _wheeled = 1;
  Timer? _wheelEnd;

  void _signal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || !_zooms) return;
    final keys = HardwareKeyboard.instance;
    if (!keys.isMetaPressed && !keys.isControlPressed) return;
    final point = event.localPosition - Offset(0, _offset);
    GestureBinding.instance.pointerSignalResolver.register(event, (event) {
      if (_wheelEnd == null) {
        _beginZoom();
        _wheeled = 1;
      }
      _wheeled *= math.exp(-(event as PointerScrollEvent).scrollDelta.dy.clamp(-90, 90) / 260);
      _zoom(_wheeled, point);
      _wheelEnd?.cancel();
      _wheelEnd = Timer(const Duration(milliseconds: 140), () {
        _wheelEnd = null;
        if (mounted) _endZoom(_wheeled, 0);
      });
    });
  }

  // ── Fading over ─────────────────────────────────────────────────────────────────────────

  _Turn? _turn;
  late final _turning = AnimationController.unbounded(vsync: this, value: 1);

  // ── Drawing ─────────────────────────────────────────────────────────────────────────────

  void _paint(Canvas canvas, Size size) {
    final layout = _layout;
    // The whole view is painted, so the colour conversion over it covers exactly that.
    canvas
      ..clipRect(Offset.zero & size)
      ..drawRect(Offset.zero & size, Paint()..color = _brush.colors.surface);
    if (layout == null || _viewport.isEmpty) return;
    // While a sidebar is on its way the desk is not yet as wide as it is laid out for.
    final fit = size.width / _viewport.width;
    final level = _turn?.level ?? 0;
    canvas
      ..translate(0, level * (1 - fit))
      ..scale(fit);
    final view = Rect.fromLTRB(
        0, level * (1 - 1 / fit), _viewport.width, level + (size.height - level) / fit);
    if (_passage case final passage?) {
      // Each half of the way has one of the two solid, so the desk never shows through the print.
      final way = _way.value.clamp(0.0, 1.0), scale = math.pow(passage.growth, way).toDouble();
      final place = Offset.lerp(passage.start, passage.end, way)!;
      // The nearer of the two is wider than the view, and moves over until it fills it. The other
      // goes along, but for where it has to lie as it was, or as it will.
      final nearer = passage.growth < 1
          ? _filling(layout, _offset, passage.end, place, scale / passage.growth)
          : _filling(passage.from, passage.offset, passage.start, place, scale);
      final along = Offset.lerp(place, nearer,
          math.min(1, 2 * (passage.growth < 1 ? way : 1 - way)).toDouble())!;
      _faded(canvas, view, 2 * way, () => _scaled(canvas, view, layout, _offset,
          from: passage.end, to: passage.growth < 1 ? nearer : along, scale: scale / passage.growth));
      _faded(canvas, view, 2 * (1 - way), () => _scaled(canvas, view, passage.from, passage.offset,
          from: passage.start, to: passage.growth < 1 ? along : nearer, scale: scale));
      return;
    }
    if (_turn case final turn?) {
      final t = _turning.value.clamp(0.0, 1.0);
      _sheet(canvas, view, layout, _offset);
      _faded(canvas, view, 1 - t, () {
        canvas.drawRect(view, Paint()..color = _brush.colors.surface);
        final lies = Offset(0, level);
        _scaled(canvas, view, turn.from, turn.offset,
            from: lies, to: lies, scale: _viewport.width / turn.from.width);
      });
      return;
    }
    if (_giving.value != 1) {
      _scaled(canvas, view, layout, _offset, from: _held, to: _held, scale: _giving.value);
    } else {
      _sheet(canvas, view, layout, _offset);
    }
  }

  void _faded(Canvas canvas, Rect view, double opacity, VoidCallback draw) {
    if (opacity <= 0) return;
    if (opacity >= 1) return draw();
    canvas.saveLayer(view, Paint()..color = Color.fromRGBO(0, 0, 0, opacity));
    draw();
    canvas.restore();
  }

  /// `to`, moved no farther than it takes for the desk that `_scaled` draws there to reach the
  /// edges of the view.
  Offset _filling(DeskLayout layout, double offset, Offset from, Offset to, double scale) {
    double moved(double to, double from, double start, double extent, double view) {
      final near = to + (start - from) * scale, far = near + extent * scale;
      if (extent * scale < view) return to;
      return near > 0 ? to - near : far < view ? to + view - far : to;
    }

    return Offset(moved(to.dx, from.dx, 0, _viewport.width, _viewport.width),
        moved(to.dy, from.dy, -offset, layout.height, _viewport.height));
  }

  /// The desk scaled so that what lay at `from` in the view lies at `to`.
  void _scaled(Canvas canvas, Rect view, DeskLayout layout, double offset,
      {required Offset from, required Offset to, required double scale}) {
    canvas
      ..save()
      ..translate(to.dx, to.dy)
      ..scale(scale)
      ..translate(-from.dx, -from.dy);
    final seen = Rect.fromLTRB(
        (view.left - to.dx) / scale + from.dx, (view.top - to.dy) / scale + from.dy, //
        (view.right - to.dx) / scale + from.dx, (view.bottom - to.dy) / scale + from.dy);
    _sheet(canvas, seen, layout, offset);
    canvas.restore();
  }

  /// What `view` shows of a desk scrolled to `offset`.
  void _sheet(Canvas canvas, Rect view, DeskLayout layout, double offset) {
    // Shadows and lifted prints reach a little past their places.
    final seen = view.inflate(30).shift(Offset(0, offset));
    canvas
      ..save()
      ..translate(0, -offset);
    for (final heading in layout.headings) {
      if (heading.place.overlaps(seen)) _brush.heading(canvas, heading, far: layout.size.far);
    }
    canvas.restore();
    final (first, end) = layout.between(seen.top, seen.bottom);
    final records = library.records, frames = library.editor.strip.frames;
    final lifted = <VoidCallback>[];
    for (var i = first; i < end; i++) {
      final photo = layout.photos[i], key = photo.key;
      final lies = layout.prints[i].shift(Offset(0, -offset));
      final record = records[key], selected = widget.selected.contains(key);
      final lift = _lifts[key] ?? 0;
      void draw() => _brush.print(
            canvas,
            lies,
            layout.size,
            _pictures[key],
            (
              lift: lift,
              selected: selected,
              hovered: key == _hovered && widget.onPress != null,
              focused: _focused(key),
              checkHovered: _checkHovered && key == _hovered,
              rating: (record?['rating'] as num?)?.toInt() ?? 0,
              flag: flagOf(records, key),
              // A negative open or read says so itself; any other photo's record does.
              edited: (photo.negative ? frames.editedAt(photo.file) : null) ??
                  record?['edit'] == true,
              video: photo.kind == 'video',
              raw: photo.kind == 'raw',
            ),
            name: photo.name,
          );
      lift > 0 ? lifted.add(draw) : draw();
    }
    for (final draw in lifted) {
      draw();
    }
  }

  bool _focused(String key) =>
      _keyboard && key == widget.focusKey && (widget.focusNode?.hasFocus ?? false);

  /// What VoiceOver reads of the desk.
  List<CustomPainterSemantics> _semantics(Size size) {
    final layout = _layout;
    if (layout == null || !library.open) return const [];
    CustomPainterSemantics node(String key, Rect place, String label, VoidCallback onTap,
            {bool? selected}) =>
        CustomPainterSemantics(
          key: ValueKey(key),
          rect: place.shift(Offset(0, -_offset)),
          properties: SemanticsProperties(
              label: label,
              button: true,
              selected: selected,
              textDirection: TextDirection.ltr,
              onTap: onTap),
        );
    final (first, end) = layout.between(_offset, _offset + size.height);
    return [
      for (var i = first; i < end; i++)
        node(layout.photos[i].key, layout.prints[i],
            [
              layout.photos[i].name,
              if (layout.photos[i].kind == 'raw') 'RAW',
              if (flagOf(library.records, layout.photos[i].key) case final flag
                  when flag != PhotoFlag.unflagged)
                flag.label,
            ].join(', '),
            () => widget.onPress?.call(layout.photos[i].key, range: false, toggle: true),
            selected: widget.selected.contains(layout.photos[i].key)),
    ];
  }

  /// A photo's picture and where it is on screen, to fly from there into the editor.
  LibraryHandoff? handoff(String key) {
    final layout = _layout, box = _content.currentContext?.findRenderObject() as RenderBox?;
    final i = layout?.indexOf(key), image = _pictures[key]?.image;
    if (i == null || image == null || box == null || !box.attached) return null;
    final inside = layout!.prints[i].deflate(layout.size.border);
    // The whole picture, of which its paper shows the middle.
    final scale = math.max(inside.width / image.width, inside.height / image.height);
    final whole = Rect.fromCenter(
        center: inside.center, width: image.width * scale, height: image.height * scale);
    Rect global(Rect r) => MatrixUtils.transformRect(box.getTransformTo(null), r);
    return LibraryHandoff(
        image: image, rect: global(whole), window: global(inside), path: layout.photos[i].file);
  }

  /// What the pictures on show are of, and which are in (for scripted checks).
  @visibleForTesting
  DeskPictures get pictures => _pictures;

  @override
  Widget build(BuildContext context) {
    final desk = LayoutBuilder(builder: (context, constraints) {
      final layout = _layOut(Size(widget.width ?? constraints.maxWidth, constraints.maxHeight));
      return Stack(children: [
        Positioned.fill(
          child: ClipRect(
            child: ColourConversion.apply(
              CustomPaint(painter: _DeskPainter(this, Listenable.merge([_repaint, _scroll]))),
            ),
          ),
        ),
        ThinScroll(
          controller: _scroll,
          child: SingleChildScrollView(
            controller: _scroll,
            child: ValueListenableBuilder(
              valueListenable: _cursor,
              builder: (context, cursor, child) => MouseRegion(
                cursor: cursor,
                onHover: (event) => _hover(event.localPosition - Offset(0, _offset)),
                onExit: (_) => _hover(null),
                child: child,
              ),
              child: Listener(
                key: _content,
                behavior: HitTestBehavior.opaque,
                onPointerDown: _down,
                onPointerMove: _moved,
                onPointerUp: _up,
                onPointerCancel: (_) => _opening = null,
                onPointerSignal: _signal,
                child: SizedBox(
                    width: double.infinity,
                    height: math.max(layout.height, constraints.maxHeight)),
              ),
            ),
          ),
        ),
        if (widget.empty != null) Positioned.fill(child: widget.empty!),
      ]);
    });
    return Listener(
      onPointerPanZoomStart: _pinchStart,
      onPointerPanZoomUpdate: _pinch,
      onPointerPanZoomEnd: _pinchEnd,
      onPointerDown: (_) {
        if (_keyboard) setState(() => _keyboard = false);
      },
      child: widget.focusNode == null
          ? desk
          : Focus(
              focusNode: widget.focusNode,
              onKeyEvent: (node, event) {
                final result = widget.onKey?.call(event) ?? KeyEventResult.ignored;
                if (result == KeyEventResult.handled && !_keyboard) setState(() => _keyboard = true);
                return result;
              },
              child: desk,
            ),
    );
  }
}

class _DeskPainter extends CustomPainter {
  _DeskPainter(this.desk, Listenable repaint) : super(repaint: repaint);
  final DeskViewState desk;

  @override
  void paint(Canvas canvas, Size size) => desk._paint(canvas, size);

  @override
  SemanticsBuilderCallback get semanticsBuilder => desk._semantics;

  @override
  bool shouldRebuildSemantics(_DeskPainter old) => true;

  // Everything drawn is the desk's own, which may have changed whenever it is built.
  @override
  bool shouldRepaint(_DeskPainter old) => true;
}
