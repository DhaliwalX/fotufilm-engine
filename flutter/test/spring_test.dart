// The springs the editor moves with: a value springs to where it is wanted, passes its mark
// only where the spring is lively, keeps its speed when it is wanted elsewhere on the way, and
// is there at once where the system asks for less motion.
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/ui/kit/spring.dart';

Widget _host(Widget child, {bool still = false}) => Directionality(
      textDirection: TextDirection.ltr,
      child: MediaQuery(
        data: MediaQueryData(disableAnimations: still),
        child: Align(alignment: Alignment.topLeft, child: child),
      ),
    );

void main() {
  test('the smooth spring comes to rest at its mark; the lively one passes it and comes back', () {
    double most(Spring spring) => [
          for (var ms = 0; ms <= spring.settle.inMilliseconds; ms += 4)
            spring.from(0, 1).x(ms / 1000),
        ].reduce((a, b) => a > b ? a : b);
    expect(most(Springs.smooth), lessThanOrEqualTo(1.0005));
    expect(most(Springs.lively), greaterThan(1.02));
    for (final spring in [Springs.smooth, Springs.lively]) {
      expect(spring.from(0, 1).isDone(spring.settle.inMilliseconds / 1000), isTrue);
      expect((spring.curve.transform(0), spring.curve.transform(1)), (0, 1));
      expect(spring.settle, lessThan(const Duration(seconds: 1)));
    }
  });

  testWidgets('a number springs to each value, and turns back without stopping when it is given '
      'another on the way', (tester) async {
    var at = 0.0;
    Widget build(double value, {bool still = false}) => _host(
          SpringBuilder(
            value: value,
            builder: (_, now, _) {
              at = now;
              return const SizedBox();
            },
          ),
          still: still,
        );
    await tester.pumpWidget(build(0));
    expect(at, 0);
    await tester.pumpWidget(build(100));
    await tester.pump(const Duration(milliseconds: 60));
    final early = at;
    expect(early, allOf(greaterThan(0), lessThan(100)));
    // Wanted back where it was while still moving forward: it carries on a moment before it
    // turns, as a thing with speed does.
    await tester.pumpWidget(build(0));
    await tester.pump(const Duration(milliseconds: 16));
    expect(at, greaterThan(early));
    await tester.pump(const Duration(seconds: 1));
    expect(at, 0);
    await tester.pumpWidget(build(40, still: true));
    expect(at, 40, reason: 'at once where less motion is asked for');
  });

  testWidgets('a box springs to the size of what it holds, or is that size at once', (tester) async {
    final box = GlobalKey();
    Widget build(double width, {bool animate = true}) => _host(
          SpringSize(key: box, animate: animate, child: SizedBox(width: width, height: 20)),
        );
    await tester.pumpWidget(build(100));
    expect(tester.getSize(find.byKey(box)), const Size(100, 20));
    await tester.pumpWidget(build(300));
    await tester.pump(const Duration(milliseconds: 60));
    final between = tester.getSize(find.byKey(box)).width;
    expect(between, allOf(greaterThan(100), lessThan(300)));
    await tester.pump(const Duration(seconds: 1));
    expect(tester.getSize(find.byKey(box)).width, 300);
    await tester.pumpWidget(build(120, animate: false));
    expect(tester.getSize(find.byKey(box)).width, 120);
    expect(tester.takeException(), isNull);
  });

  testWidgets('what goes stays to spring out, unpressed, and is then gone', (tester) async {
    var pressed = 0;
    late Animation<double> shown;
    Widget build(bool there) => _host(
          SpringPresence(
            builder: (_, animation, child) {
              shown = animation;
              return FadeTransition(opacity: animation.drive(springUnit), child: child);
            },
            child: there
                ? GestureDetector(
                    key: const ValueKey('it'),
                    behavior: HitTestBehavior.opaque,
                    onTap: () => pressed++,
                    child: const SizedBox(width: 50, height: 50),
                  )
                : null,
          ),
        );
    const it = ValueKey('it');
    await tester.pumpWidget(build(false));
    expect(find.byKey(it), findsNothing);
    await tester.pumpWidget(build(true));
    await tester.pump(const Duration(milliseconds: 60));
    expect(shown.value, allOf(greaterThan(0), lessThan(1)));
    await tester.pump(const Duration(seconds: 1));
    expect(shown.value, 1);
    await tester.tap(find.byKey(it));
    expect(pressed, 1);
    await tester.pumpWidget(build(false));
    await tester.pump(const Duration(milliseconds: 60));
    expect(find.byKey(it), findsOneWidget, reason: 'going');
    await tester.tap(find.byKey(it), warnIfMissed: false);
    expect(pressed, 1);
    await tester.pump(const Duration(seconds: 1));
    expect(find.byKey(it), findsNothing);
  });
}
