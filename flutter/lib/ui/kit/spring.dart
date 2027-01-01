// Motion is springs: a thing moves to where it is wanted as if pulled there, keeps the speed it
// has when it is wanted somewhere else part of the way, and comes to rest when it is there, not
// when a clock says so. Nothing here takes a duration and a curve.
//
//   Springs.smooth, .lively, .quick  the springs the editor moves with
//   controller.springTo(1)           moves an AnimationController.unbounded with a spring
//   SpringBuilder                    a number that springs to each new value it is given
//   SpringPresence                   something that springs in when it comes and out when it goes
//   SpringSize                       a box that springs to the size of what it holds
//   SpringEdge                       a bar that comes in from an edge, pushing what is beside it
//   SpringSlot, SpringSwap           a control in a row that comes and goes, and one in another's place
//   SpringOpacity, SpringColor       a fade, and a colour that changes
//   SpringLoop                       what goes on until something is done, pull after pull
//   SpringRect                       a rectangle that springs to where it is wanted
//   springScroll                     a list that springs to a place in it
//   spring.curve, spring.settle      for the framework's own fades, which take a curve: the
//                                    spring's path from rest, and how long it takes to settle
import 'dart:math' as math;

import 'package:flutter/physics.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

/// One spring: how fast it moves and how far it passes its mark before it settles.
class Spring {
  /// `period` sets the pace (about how long the move looks to take); `bounce` is how much of
  /// the way it passes its mark, none at 0.
  Spring({required this.period, double bounce = 0})
    : description = SpringDescription.withDurationAndBounce(duration: period, bounce: bounce);

  final Duration period;
  final SpringDescription description;

  /// The move from `start` to `end`, begun at `velocity` (per second). It is over once it is
  /// `within` that much of the end and all but still, and ends exactly there.
  Simulation from(double start, double end, {double velocity = 0, double within = .001}) =>
      SpringSimulation(
        description,
        start,
        end,
        velocity,
        snapToEnd: true,
        tolerance: Tolerance(distance: within, velocity: within * 10),
      );

  /// How long the spring takes from rest to settle.
  late final Duration settle = () {
    final move = from(0, 1);
    var seconds = .05;
    while (seconds < 3 && !move.isDone(seconds)) {
      seconds += .01;
    }
    return Duration(milliseconds: (seconds * 1000).round());
  }();

  /// The spring's path from rest to its mark over [settle], for what takes a curve.
  late final Curve curve = _SpringCurve(this);
}

class _SpringCurve extends Curve {
  _SpringCurve(this.spring);
  final Spring spring;
  late final _move = spring.from(0, 1);
  late final _seconds = spring.settle.inMilliseconds / 1000;

  @override
  double transformInternal(double t) => _move.x(t * _seconds);
}

/// The springs the editor moves with.
abstract final class Springs {
  /// Comes to rest without passing its mark: sizes, fades, what gives way to something else.
  static final smooth = Spring(period: const Duration(milliseconds: 300));

  /// Passes its mark a little and comes back: what arrives.
  static final lively = Spring(period: const Duration(milliseconds: 380), bounce: .3);

  /// Smooth and over sooner: what answers a pointer, menus and tips.
  static final quick = Spring(period: const Duration(milliseconds: 180));
}

/// A spring's value kept between nothing and all, for an opacity: a spring may pass its mark.
const Animatable<double> springUnit = _Unit();

class _Unit extends Animatable<double> {
  const _Unit();

  @override
  double transform(double t) => t.clamp(0.0, 1.0);
}

extension SpringController on AnimationController {
  /// Moves to `target` with a spring, from where it is and at the speed it has. The controller
  /// is to be unbounded where the spring may pass its mark.
  TickerFuture springTo(double target, {Spring? spring, double within = .001}) => animateWith(
    (spring ?? Springs.smooth).from(value, target, velocity: velocity, within: within),
  );
}

/// A number that springs to each value it is given, keeping its speed when it is given another
/// on the way. With `from` it starts there and springs to its value at once.
class SpringBuilder extends StatefulWidget {
  const SpringBuilder({
    super.key,
    required this.value,
    this.from,
    this.spring,
    this.within = .001,
    required this.builder,
    this.child,
  });

  final double value;
  final double? from;
  final Spring? spring;
  final double within;
  final ValueWidgetBuilder<double> builder;
  final Widget? child;

  @override
  State<SpringBuilder> createState() => _SpringBuilderState();
}

class _SpringBuilderState extends State<SpringBuilder> with SingleTickerProviderStateMixin {
  late final _at = AnimationController.unbounded(vsync: this, value: widget.from ?? widget.value);
  double? _wanted;

  void _go() {
    if (_wanted == widget.value) return;
    _wanted = widget.value;
    if (MediaQuery.disableAnimationsOf(context)) {
      _at.value = widget.value;
    } else if (_at.value != widget.value || _at.isAnimating) {
      _at.springTo(widget.value, spring: widget.spring, within: widget.within);
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _go();
  }

  @override
  void didUpdateWidget(SpringBuilder old) {
    super.didUpdateWidget(old);
    _go();
  }

  @override
  void dispose() {
    _at.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _at,
    child: widget.child,
    builder: (context, child) => widget.builder(context, _at.value, child),
  );
}

/// Something that is there or not: it springs in when it comes, and stays to spring out when
/// it goes, no longer pressed. `builder` shows it by how far in it is, 0 gone and 1 there; the
/// spring may pass either, so an opacity takes `shown.drive(springUnit)`.
class SpringPresence extends StatefulWidget {
  const SpringPresence({
    super.key,
    required this.child,
    required this.builder,
    this.arriving,
    this.leaving,
    this.appears = false,
  });

  /// What is there; null when nothing is.
  final Widget? child;
  final Widget Function(BuildContext context, Animation<double> shown, Widget child) builder;

  /// The springs it comes and goes with: lively and smooth unless given.
  final Spring? arriving, leaving;

  /// Whether what is there when this is first built springs in too, instead of being there.
  final bool appears;

  @override
  State<SpringPresence> createState() => _SpringPresenceState();
}

class _SpringPresenceState extends State<SpringPresence> with SingleTickerProviderStateMixin {
  late final _shown = AnimationController.unbounded(
    vsync: this,
    value: widget.child != null && !widget.appears ? 1 : 0,
  );

  /// What was there, while it goes.
  Widget? _last;
  bool? _there;

  void _go() {
    final there = widget.child != null;
    if (there) _last = widget.child;
    if (there == _there) return;
    _there = there;
    final target = there ? 1.0 : 0.0;
    if (MediaQuery.disableAnimationsOf(context)) {
      _shown.value = target;
      if (!there) _last = null;
      return;
    }
    if (_shown.value == target && !_shown.isAnimating) return;
    final move = _shown.springTo(
      target,
      spring: there ? widget.arriving ?? Springs.lively : widget.leaving ?? Springs.smooth,
    );
    if (!there) {
      // Gone: nothing is left of it.
      move.whenComplete(() {
        if (mounted && widget.child == null && !_shown.isAnimating) setState(() => _last = null);
      });
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _go();
  }

  @override
  void didUpdateWidget(SpringPresence old) {
    super.didUpdateWidget(old);
    _go();
  }

  @override
  void dispose() {
    _shown.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final held = widget.child ?? _last;
    if (held == null) return const SizedBox.shrink();
    return IgnorePointer(
      ignoring: widget.child == null,
      child: widget.builder(context, _shown.view, held),
    );
  }
}

/// Something at an edge of the window that takes its room by how far in it is, `shown` of its own
/// height, or of its width at a `side`: what is beside it is attached to it, and moves as it does.
/// It slides in from beyond the edge, the bottom one unless `top` or `side`. A spring that passes
/// its mark takes that much more room, which `color` fills.
class SpringEdge extends StatelessWidget {
  const SpringEdge(
      {super.key, required this.shown, this.top = false, this.side, this.color, required this.child});
  final Animation<double> shown;
  final bool top;

  /// The left or the right edge.
  final AxisDirection? side;
  final Color? color;
  final Widget child;

  @override
  Widget build(BuildContext context) => ClipRect(
    child: ColoredBox(
      color: color ?? const Color(0x00000000),
      child: AnimatedBuilder(
        animation: shown,
        child: child,
        builder: (context, child) => Align(
          alignment: switch (side) {
            AxisDirection.left => Alignment.topRight,
            AxisDirection.right => Alignment.topLeft,
            _ => top ? Alignment.bottomCenter : Alignment.topCenter,
          },
          widthFactor: side == null ? null : math.max(0, shown.value),
          heightFactor: side == null ? math.max(0, shown.value) : null,
          child: child,
        ),
      ),
    ),
  );
}

/// Something in a row that is there or not: the row opens for it as it fades in, and closes after it.
class SpringSlot extends StatelessWidget {
  const SpringSlot({super.key, required this.child});
  final Widget? child;

  @override
  Widget build(BuildContext context) => SpringPresence(
    arriving: Springs.smooth,
    builder: (context, shown, child) => FadeTransition(
      opacity: shown.drive(springUnit),
      child: AnimatedBuilder(
        animation: shown,
        child: child,
        builder: (context, child) => ClipRect(
          clipBehavior: shown.value == 1 ? Clip.none : Clip.hardEdge,
          child: Align(widthFactor: math.max(0, shown.value), child: child),
        ),
      ),
    ),
    child: child,
  );
}

/// What gives its place in a bar to something else: without `shown` it has moved up out of it as it
/// faded, keeping its room and its state. [SpringSwap.comes] is what comes in from below meanwhile.
class SpringSwap extends StatelessWidget {
  const SpringSwap({super.key, required this.shown, required this.child});
  final bool shown;
  final Widget child;

  static const _way = 10.0;

  /// Something there only while it has the place, or null.
  static Widget comes({required Widget? child}) => SpringPresence(
    arriving: Springs.smooth,
    builder: (context, shown, child) => AnimatedBuilder(
      animation: shown,
      child: child,
      builder: (context, child) => _moved(shown.value, _way, child!),
    ),
    child: child,
  );

  static Widget _moved(double shown, double way, Widget child) => Opacity(
    opacity: shown.clamp(0.0, 1.0),
    child: Transform.translate(offset: Offset(0, way * (1 - shown)), child: child),
  );

  @override
  Widget build(BuildContext context) => IgnorePointer(
    ignoring: !shown,
    child: ExcludeFocus(
      excluding: !shown,
      child: ExcludeSemantics(
        excluding: !shown,
        child: SpringBuilder(
          value: shown ? 1 : 0,
          spring: Springs.smooth,
          child: child,
          builder: (context, value, child) => _moved(value, -_way, child!),
        ),
      ),
    ),
  );
}

/// A box that springs to the size of what it holds, which it keeps against `alignment` and
/// clips while it is the smaller. With `animate` false it is that size at once.
class SpringSize extends StatefulWidget {
  const SpringSize({
    super.key,
    this.spring,
    this.alignment = Alignment.center,
    this.animate = true,
    this.child,
  });

  final Spring? spring;
  final AlignmentGeometry alignment;
  final bool animate;
  final Widget? child;

  @override
  State<SpringSize> createState() => _SpringSizeState();
}

class _SpringSizeState extends State<SpringSize> with TickerProviderStateMixin {
  late final _width = AnimationController.unbounded(vsync: this);
  late final _height = AnimationController.unbounded(vsync: this);

  @override
  void dispose() {
    _width.dispose();
    _height.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => _SpringSizeBox(
    width: _width,
    height: _height,
    spring: widget.spring ?? Springs.smooth,
    alignment: widget.alignment,
    textDirection: Directionality.maybeOf(context),
    animate: widget.animate && !MediaQuery.disableAnimationsOf(context),
    child: widget.child,
  );
}

class _SpringSizeBox extends SingleChildRenderObjectWidget {
  const _SpringSizeBox({
    required this.width,
    required this.height,
    required this.spring,
    required this.alignment,
    required this.textDirection,
    required this.animate,
    super.child,
  });

  final AnimationController width, height;
  final Spring spring;
  final AlignmentGeometry alignment;
  final TextDirection? textDirection;
  final bool animate;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderSpringSize(width, height, spring, animate, alignment, textDirection);

  @override
  void updateRenderObject(BuildContext context, _RenderSpringSize box) {
    box
      ..spring = spring
      ..animate = animate
      ..alignment = alignment
      ..textDirection = textDirection;
  }
}

class _RenderSpringSize extends RenderAligningShiftedBox {
  _RenderSpringSize(
    this._width,
    this._height,
    this.spring,
    this._animate,
    AlignmentGeometry alignment,
    TextDirection? textDirection,
  ) : super(alignment: alignment, textDirection: textDirection);

  final AnimationController _width, _height;
  Spring spring;

  bool _animate;
  set animate(bool value) {
    if (value == _animate) return;
    _animate = value;
    markNeedsLayout();
  }

  /// The size it is going to, and whether what it holds is the larger just now.
  Size? _target;
  bool _clips = false;
  bool _laying = false;

  void _moved() {
    if (!_laying) markNeedsLayout();
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _width.addListener(_moved);
    _height.addListener(_moved);
  }

  @override
  void detach() {
    _width.removeListener(_moved);
    _height.removeListener(_moved);
    super.detach();
  }

  @override
  Size computeDryLayout(covariant BoxConstraints constraints) => child == null
      ? constraints.smallest
      : constraints.constrain(child!.getDryLayout(constraints));

  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      _target = null;
      _clips = false;
      size = constraints.smallest;
      return;
    }
    child.layout(constraints, parentUsesSize: true);
    final wanted = child.size;
    _laying = true;
    if (_target == null || !_animate) {
      _width.value = wanted.width;
      _height.value = wanted.height;
    } else if (wanted != _target) {
      // A quarter of a point is as near as a size needs to come.
      _width.animateWith(
        spring.from(_width.value, wanted.width, velocity: _width.velocity, within: .25),
      );
      _height.animateWith(
        spring.from(_height.value, wanted.height, velocity: _height.velocity, within: .25),
      );
    }
    _laying = false;
    _target = wanted;
    size = constraints.constrain(Size(math.max(0, _width.value), math.max(0, _height.value)));
    alignChild();
    _clips = size.width < wanted.width - .01 || size.height < wanted.height - .01;
  }

  @override
  void paint(PaintingContext context, Offset offset) {
    if (child != null && _clips) {
      _clip.layer = context.pushClipRect(
        needsCompositing,
        offset,
        Offset.zero & size,
        super.paint,
        oldLayer: _clip.layer,
      );
    } else {
      _clip.layer = null;
      super.paint(context, offset);
    }
  }

  final _clip = LayerHandle<ClipRectLayer>();

  @override
  void dispose() {
    _clip.layer = null;
    super.dispose();
  }
}

/// Something that fades to each opacity it is given; with `from`, first from there.
class SpringOpacity extends StatelessWidget {
  const SpringOpacity({super.key, required this.opacity, this.from, this.spring, this.child});
  final double opacity;
  final double? from;
  final Spring? spring;
  final Widget? child;

  @override
  Widget build(BuildContext context) => SpringBuilder(
    value: opacity,
    from: from,
    spring: spring ?? Springs.quick,
    child: child,
    builder: (context, value, child) => Opacity(opacity: value.clamp(0.0, 1.0), child: child),
  );
}

/// A colour that springs to each it is given.
class SpringColor extends StatefulWidget {
  const SpringColor({super.key, required this.color, this.spring, required this.builder, this.child});
  final Color color;
  final Spring? spring;
  final ValueWidgetBuilder<Color> builder;
  final Widget? child;

  @override
  State<SpringColor> createState() => _SpringColorState();
}

class _SpringColorState extends State<SpringColor> with SingleTickerProviderStateMixin {
  late final _at = AnimationController.unbounded(vsync: this, value: 1);
  late Color _from = widget.color, _to = widget.color;

  Color get _now => Color.lerp(_from, _to, _at.value.clamp(0.0, 1.0))!;

  @override
  void didUpdateWidget(SpringColor old) {
    super.didUpdateWidget(old);
    if (widget.color == _to) return;
    if (MediaQuery.maybeDisableAnimationsOf(context) ?? false) {
      _from = _to = widget.color;
      return;
    }
    _from = _now;
    _to = widget.color;
    _at.value = 0;
    _at.springTo(1, spring: widget.spring ?? Springs.quick);
  }

  @override
  void dispose() {
    _at.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _at,
    child: widget.child,
    builder: (context, child) => widget.builder(context, _now, child),
  );
}

/// Goes on for as long as it is shown: a spring pulls it on by one, and when it is nearly there
/// pulls again. `builder` takes how far it has come, which it may read as turns or as steps.
class SpringLoop extends StatefulWidget {
  const SpringLoop({super.key, this.spring, required this.builder, this.child});
  final Spring? spring;
  final ValueWidgetBuilder<double> builder;
  final Widget? child;

  @override
  State<SpringLoop> createState() => _SpringLoopState();
}

class _SpringLoopState extends State<SpringLoop> with SingleTickerProviderStateMixin {
  static final _pull = Spring(period: const Duration(milliseconds: 900));
  late final _at = AnimationController.unbounded(vsync: this);

  @override
  void initState() {
    super.initState();
    _on(1);
  }

  void _on(double target) => _at
      .springTo(target, spring: widget.spring ?? _pull, within: .02)
      .whenComplete(() {
        if (mounted) _on(target + 1);
      });

  @override
  void dispose() {
    _at.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _at,
    child: widget.child,
    builder: (context, child) => widget.builder(context, _at.value, child),
  );
}

/// A rectangle that springs to where it is wanted, each edge at the speed it has. Where it is wanted
/// may move at every frame, and the spring pulls on towards it.
class SpringRect extends ChangeNotifier {
  SpringRect(TickerProvider vsync) {
    _ticker = vsync.createTicker(_step);
  }

  late final Ticker _ticker;
  Duration _stepped = Duration.zero;
  final _at = List.filled(4, 0.0), _speed = List.filled(4, 0.0), _wanted = List.filled(4, 0.0);
  Spring _spring = Springs.smooth;

  Rect get value => Rect.fromLTRB(_at[0], _at[1], _at[2], _at[3]);
  bool get isAnimating => _ticker.isActive;

  static void _set(List<double> edges, Rect rect) =>
      edges.setAll(0, [rect.left, rect.top, rect.right, rect.bottom]);

  /// Puts it at `rect`, at rest.
  void jumpTo(Rect rect) {
    _ticker.stop();
    _set(_at, rect);
    _speed.fillRange(0, 4, 0);
    notifyListeners();
  }

  /// Sends it to `rect`. Listeners hear of every step, the last with nothing animating.
  void springTo(Rect rect, {Spring? spring}) {
    _set(_wanted, rect);
    _spring = spring ?? Springs.smooth;
    if (_ticker.isActive) return;
    _stepped = Duration.zero;
    _ticker.start();
  }

  void _step(Duration elapsed) {
    final seconds = (elapsed - _stepped).inMicroseconds / 1e6;
    _stepped = elapsed;
    if (seconds <= 0) return;
    var there = true;
    for (var i = 0; i < 4; i++) {
      final move = SpringSimulation(_spring.description, _at[i], _wanted[i], _speed[i]);
      _at[i] = move.x(seconds);
      _speed[i] = move.dx(seconds);
      // A quarter of a point is as near as a place needs to come.
      there = there && (_at[i] - _wanted[i]).abs() < .25 && _speed[i].abs() < 2.5;
    }
    if (there) {
      _ticker.stop();
      _at.setAll(0, _wanted);
      _speed.fillRange(0, 4, 0);
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }
}

/// Springs a list to `target`.
void springScroll(ScrollController scroll, double target, {Spring? spring}) {
  final position = scroll.position;
  if (position is! ScrollPositionWithSingleContext) return scroll.jumpTo(target);
  position.beginActivity(
    BallisticScrollActivity(
      position,
      (spring ?? Springs.smooth).from(position.pixels, target, within: .5),
      position.context.vsync,
      false,
    ),
  );
}
