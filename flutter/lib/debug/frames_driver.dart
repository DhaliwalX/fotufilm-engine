// The driver's frame-rate checks: a gesture fed to the editor once every screen refresh, as a hand
// on a trackpad or a slider does, and what each refresh then showed.
//
//   {"frames": "pinch", "ms": 2000}   zooms in and out around the viewer's middle
//   {"frames": "pan", "ms": 2000}     moves a magnified photograph around (zoom first)
//   {"frames": "steps", "ms": 2000}   zooms with the keys' steps, in and out, twice a second
//   {"frames": "nudge", "ms": 2000}   pinches in bursts with rests between, as fingers do
//   {"frames": "ev", "ms": 2000}      moves a slider, by its parameter
//   {"held": ["ev", 0.8]}             moves a slider and holds it, and logs whether the detail layer
//                                     covers it with an older edit, then the time to sharp
//   {"flight": "/dir/a.nef"}          opens a photo of a library folder with its picture flying from
//                                     a tile, and logs each change of what the viewer shows: the
//                                     photograph under it and where, and the flying picture
//   {"framesAll": 400}                moves every slider on offer for so long, and logs how many
//                                     develops of each reached the screen, slowest first
//   {"pinch": [x, y, 0.2], "ms": 900}  a trackpad's pinch at a point of the window, to a fifth
//   {"scroll": [x, y, 60], "ms": 1000}  the wheel turned so far at every refresh, at a point of it
//   {"shots": ["name", 6, 60]}        the window's pixels six times, 60 ms apart, to name-0.png and
//                                     on, the next commands running meanwhile
//   {"deskFilled": 30}                waits up to 30 s until every print in view on the library's desk
//                                     has its picture, and logs how many had after each while
//   {"timings": true}                 notes every frame until {"timings": false}, which logs them
//
// Logs the refreshes between frames (how many were missed, and when), the time Flutter took to build and
// raster each, how the native photo layer kept up, and how many develops reached the screen meanwhile.
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../model/editor.dart';
import '../model/panel_controls.dart';
import '../ui/workspace/library/desk_view.dart' show DeskViewState;
import '../ui/workspace/picture.dart' show EnginePicture, PresentedLayer;
import '../ui/workspace/viewer.dart' show PhotoCanvas;

Future<void> runFramesCommand(
    Map<String, dynamic> c, EditorModel editor, GlobalKey boundary, void Function(String) log) async {
  if (c['frames'] case final String gesture) {
    await _frames(gesture, (c['ms'] as num?)?.toInt() ?? 2000, editor, boundary, log);
  }
  if (c['flight'] case final String path) await _flight(path, editor, boundary, log);
  if (c['held'] case [final String key, final num value]) {
    final renderer = editor.renderer!;
    for (var i = 1; i <= 20; i++) {
      editor.setParam(key, value * i / 20);
      await Future<void>.delayed(const Duration(milliseconds: 16));
    }
    await Future<void>.delayed(const Duration(milliseconds: 300));
    log('held $key: edit changed, detail on show='
        '${_detailShown(boundary)} of the edit on show='
        '${editor.active?.detail?.signature == renderer.signatureOf(editor.active!)}');
    final clock = Stopwatch()..start();
    editor.endEdit();
    await Future<void>.delayed(const Duration(milliseconds: 1));
    while (renderer.busy) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    log('  let go: sharp after ${clock.elapsedMilliseconds}ms');
  }
  if (c['pinch'] case [final num x, final num y, final num scale]) {
    await _pinch(Offset(x.toDouble(), y.toDouble()), scale.toDouble(),
        (c['ms'] as num?)?.toInt() ?? 900);
  }
  if (c['scroll'] case [final num x, final num y, final num dy]) {
    await _scroll(Offset(x.toDouble(), y.toDouble()), dy.toDouble(),
        (c['ms'] as num?)?.toInt() ?? 1000);
  }
  if (c['shots'] case [final String name, final int count, final int every]) {
    unawaited(_shots(name, count, every, boundary));
  }
  if (c['deskFilled'] case final num seconds) await _deskFilled(seconds, boundary, log);
  if (c['timings'] case final bool on) _time(on, log);
  if (c['framesAll'] case final num ms) await _framesAll(ms.toInt(), editor, log);
}

Future<void> _deskFilled(num seconds, GlobalKey boundary, void Function(String) log) async {
  DeskViewState? desk;
  void visit(Element e) {
    if (desk != null) return;
    if (e case StatefulElement(state: final DeskViewState state)) {
      desk = state;
    } else {
      e.visitChildren(visit);
    }
  }

  boundary.currentContext!.visitChildElements(visit);
  if (desk == null) return log('no desk');
  final clock = Stopwatch()..start(), seen = <String>[];
  var next = 0;
  while (clock.elapsedMilliseconds < seconds * 1000) {
    final (there, all) = desk!.filled;
    if (there == all || clock.elapsedMilliseconds >= next) {
      seen.add('$there/$all at ${clock.elapsedMilliseconds}ms');
      next = next == 0 ? 250 : next * 2;
    }
    if (all > 0 && there == all) break;
    await Future<void>.delayed(const Duration(milliseconds: 16));
  }
  log('desk ${seen.join(', ')}');
}

Future<void> _pinch(Offset at, double scale, int ms) async {
  final binding = GestureBinding.instance, clock = Stopwatch()..start();
  const id = 890;
  binding.handlePointerEvent(PointerPanZoomStartEvent(pointer: id, position: at));
  while (clock.elapsedMilliseconds < ms) {
    await SchedulerBinding.instance.endOfFrame;
    binding.handlePointerEvent(PointerPanZoomUpdateEvent(
        pointer: id,
        position: at,
        timeStamp: clock.elapsed,
        scale: math.pow(scale, math.min(1, clock.elapsedMilliseconds / ms)).toDouble()));
    SchedulerBinding.instance.scheduleFrame();
  }
  binding.handlePointerEvent(
      PointerPanZoomEndEvent(pointer: id, position: at, timeStamp: clock.elapsed));
}

/// The wheel turned `dy` further at every refresh for `ms`.
Future<void> _scroll(Offset at, double dy, int ms) async {
  final clock = Stopwatch()..start();
  while (clock.elapsedMilliseconds < ms) {
    await SchedulerBinding.instance.endOfFrame;
    GestureBinding.instance.handlePointerEvent(PointerScrollEvent(
        position: at, scrollDelta: Offset(0, dy), timeStamp: clock.elapsed));
    SchedulerBinding.instance.scheduleFrame();
  }
}

Future<void> _shots(String name, int count, int every, GlobalKey boundary) async {
  final render = boundary.currentContext!.findRenderObject() as RenderRepaintBoundary;
  final taken = <Future<ui.Image>>[];
  for (var i = 0; i < count; i++) {
    taken.add(render.toImage(pixelRatio: 1));
    await Future<void>.delayed(Duration(milliseconds: every));
  }
  for (final (i, image) in (await Future.wait(taken)).indexed) {
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    File('${Platform.environment['FOTUFILM_DRIVER_DIR']}/$name-$i.png')
        .writeAsBytesSync(png!.buffer.asUint8List());
  }
}

final _timings = <ui.FrameTiming>[];

void _time(bool on, void Function(String) log) {
  if (on) {
    _timings.clear();
    return SchedulerBinding.instance.addTimingsCallback(_timings.addAll);
  }
  SchedulerBinding.instance.removeTimingsCallback(_timings.addAll);
  String spread(Duration Function(ui.FrameTiming) of) {
    final ms = [for (final t in _timings) of(t).inMicroseconds / 1000]..sort();
    if (ms.isEmpty) return 'none';
    return 'middle ${ms[ms.length ~/ 2].toStringAsFixed(1)} '
        '95% ${ms[ms.length * 95 ~/ 100].toStringAsFixed(1)} most ${ms.last.toStringAsFixed(1)} ms';
  }

  final starts = [for (final t in _timings) t.timestampInMicroseconds(ui.FramePhase.vsyncStart)]..sort();
  final gaps = [for (var i = 1; i < starts.length; i++) (starts[i] - starts[i - 1]) / 1000]..sort();
  final late = gaps.where((g) => g > 25).length;
  if (gaps.isNotEmpty) log('  $late of ${gaps.length} came late, the most ${gaps.last.toStringAsFixed(0)} ms');
  if (late > 0) {
    log('  late: ${[
      for (var i = 1; i < starts.length; i++)
        if (starts[i] - starts[i - 1] > 25000)
          '${((starts[i] - starts[i - 1]) / 1000).round()} ms after ${((starts[i - 1] - starts.first) / 1000).round()}',
    ].join(', ')}');
  }
  log('frames ${_timings.length} build ${spread((t) => t.buildDuration)} '
      'raster ${spread((t) => t.rasterDuration)}');
}

/// Every slider in turn, moved each refresh over a third of its track around its value.
Future<void> _framesAll(int ms, EditorModel editor, void Function(String) log) async {
  final renderer = editor.renderer!;
  final edit = editor.edit;
  final rates = <(double, String)>[];
  for (final row in PanelControls(editor).describe()) {
    final id = row['id'] as String;
    final profile = id.startsWith('profile:');
    if (row['kind'] != 'slider' || row['available'] != true) continue;
    if (!profile && !id.startsWith('param:')) continue;
    final min = (row['min'] as num).toDouble(), max = (row['max'] as num).toDouble();
    final from = ((row['value'] as num?)?.toDouble() ?? min).clamp(min, max);
    final toward = from - min > max - from ? min : max;
    final before = renderer.developed;
    final done = Completer<void>();
    var refreshes = 0;
    late final Ticker ticker;
    ticker = Ticker((elapsed) {
      if (elapsed.inMilliseconds >= ms) {
        ticker.stop();
        done.complete();
        return;
      }
      refreshes++;
      final value = from + (toward - from) / 3 * (elapsed.inMicroseconds / 1000 / ms);
      if (profile) {
        editor.setProfile(id.substring(8), value);
      } else {
        editor.setParam(id.substring(6), value);
      }
    })
      ..start();
    await done.future;
    ticker.dispose();
    rates.add(((renderer.developed - before) * 1000 / ms, '$id ${refreshes * 1000 ~/ ms}fps'));
    editor.endEdit();
    editor.restore(edit);
    while (renderer.busy) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }
  rates.sort((a, b) => a.$1.compareTo(b.$1));
  for (final (rate, id) in rates) {
    log('  ${rate.toStringAsFixed(0)} develops/s  $id');
  }
}

Future<void> _frames(String gesture, int ms, EditorModel editor, GlobalKey boundary,
    void Function(String) log) async {
  final binding = GestureBinding.instance;
  final middle = _viewer(boundary).center;
  final renderer = editor.renderer!;
  const pointer = 7001;
  final startZoom = editor.view.zoom;
  final startValue = ((editor.edit['params'] as Map?)?[gesture] as num?)?.toDouble() ?? 0;

  // One step of the gesture, `t` seconds in.
  void Function(double t) step;
  var last = Offset.zero;
  switch (gesture) {
    case 'pinch':
      binding.handlePointerEvent(PointerPanZoomStartEvent(pointer: pointer, position: middle));
      step = (t) => binding.handlePointerEvent(PointerPanZoomUpdateEvent(
          pointer: pointer, position: middle, scale: math.exp(1.2 * (1 - math.cos(t * 2 * math.pi)))));
    case 'steps':
      var taken = 0;
      step = (t) {
        if (t * 2 < taken) return SchedulerBinding.instance.scheduleFrame();
        taken++ % 4 < 2 ? editor.zoomIn() : editor.zoomOut();
      };
    case 'nudge':
      // A quarter second of pinch, then a quarter second still: long enough for a develop.
      binding.handlePointerEvent(PointerPanZoomStartEvent(pointer: pointer, position: middle));
      step = (t) {
        final moved = (t * 2).floor() / 2 / 2 + math.min(t % .5, .25);
        if (t % .5 < .25) {
          binding.handlePointerEvent(PointerPanZoomUpdateEvent(
              pointer: pointer, position: middle,
              scale: math.exp(1.2 * (1 - math.cos(moved * 2 * math.pi)))));
        } else {
          SchedulerBinding.instance.scheduleFrame();
        }
      };
    case 'pan':
      binding.handlePointerEvent(PointerPanZoomStartEvent(pointer: pointer, position: middle));
      step = (t) {
        final pan = Offset(math.sin(t * 2 * math.pi), 1 - math.cos(t * 2 * math.pi)) * 200;
        binding.handlePointerEvent(PointerPanZoomUpdateEvent(
            pointer: pointer, position: middle, pan: pan, panDelta: pan - last));
        last = pan;
      };
    default:
      step = (t) => editor.setParam(gesture, startValue + math.sin(t * 2 * math.pi));
  }

  await _nativeStats(); // starts them over
  final timings = <ui.FrameTiming>[];
  // The first develops of the gesture, each `edge:milliseconds@when`.
  final drafts = <String>[];
  Object? seen = renderer.lastPreview;
  void collect(List<ui.FrameTiming> more) => timings.addAll(more);
  SchedulerBinding.instance.addTimingsCallback(collect);
  final developed = renderer.developed;
  // The gesture ends on the frame after `ms`; the first frames warm up and are not counted.
  final done = Completer<void>();
  Duration? began;
  late final Ticker ticker;
  ticker = Ticker((elapsed) {
    began ??= elapsed;
    final t = (elapsed - began!).inMicroseconds / 1e6;
    if (t * 1000 >= ms) {
      ticker.stop();
      done.complete();
      return;
    }
    final now = renderer.lastPreview;
    if (!identical(now, seen) && drafts.length < 14) {
      seen = now;
      drafts.add('${now?['width']}:${(now?['elapsed'] as num?)?.toStringAsFixed(0)}@${(t * 1000).round()}');
    }
    step(t);
  })
    ..start();
  await done.future;
  final develops = renderer.developed - developed;
  final lastSize = renderer.lastPreview ?? const {};
  final native = await _nativeStats();
  // Timings arrive in batches, up to a second late.
  await Future<void>.delayed(const Duration(milliseconds: 1200));
  SchedulerBinding.instance.removeTimingsCallback(collect);
  ticker.dispose();
  if (gesture == 'steps') {
    editor.setZoom(startZoom);
  } else if (const {'pinch', 'nudge', 'pan'}.contains(gesture)) {
    binding.handlePointerEvent(PointerPanZoomEndEvent(pointer: pointer, position: middle));
    if (gesture != 'pan') editor.setZoom(startZoom);
  } else {
    editor.setParam(gesture, startValue);
    editor.endEdit();
  }

  final first = timings.first.timestampInMicroseconds(ui.FramePhase.vsyncStart);
  final counted = [
    for (final f in timings)
      if (f.timestampInMicroseconds(ui.FramePhase.vsyncStart) - first < ms * 1000) f,
  ];
  final refresh = ui.PlatformDispatcher.instance.views.first.display.refreshRate;
  final gaps = <double>[
    for (var i = 1; i < counted.length; i++)
      (counted[i].timestampInMicroseconds(ui.FramePhase.vsyncStart) -
              counted[i - 1].timestampInMicroseconds(ui.FramePhase.vsyncStart)) /
          1000,
  ];
  final period = 1000 / refresh;
  final missed = gaps.fold(0, (n, g) => n + math.max(0, (g / period).round() - 1));
  String spread(Iterable<double> values) {
    final v = [...values]..sort();
    if (v.isEmpty) return '-';
    double at(double p) => v[(v.length * p).floor().clamp(0, v.length - 1)];
    return '${at(.5).toStringAsFixed(1)}/${at(.95).toStringAsFixed(1)}/${v.last.toStringAsFixed(1)}';
  }

  log('frames $gesture ${ms}ms at ${refresh.round()}Hz: ${counted.length} frames '
      '${(counted.length * 1000 / ms).toStringAsFixed(1)}fps missed=$missed '
      'develops=${(develops * 1000 / ms).toStringAsFixed(1)}/s '
      'at ${lastSize['width']}x${lastSize['height']} ${(lastSize['elapsed'] as num?)?.toStringAsFixed(1)}ms '
      'ms p50/p95/max gap=${spread(gaps)} '
      'build=${spread(counted.map((f) => f.buildDuration.inMicroseconds / 1000))} '
      'raster=${spread(counted.map((f) => f.rasterDuration.inMicroseconds / 1000))}');
  if (drafts.isNotEmpty) log('  develops (edge:ms@when) ${drafts.join(' ')}');
  if (native != null) {
    final draws = native['draws']!, gaps = native['gaps']!;
    log('  photo layer: ${(draws.length * 1000 / ms).toStringAsFixed(1)} draws/s, '
        '${(gaps.length * 1000 / ms).toStringAsFixed(1)} shown/s, '
        'ms p50/p95/max on the main thread=${spread(draws)} between shown=${spread(gaps)}');
  }
}

/// The photo layer's own timings since they were last asked for; null without a native layer.
Future<Map<String, List<double>>?> _nativeStats() async {
  try {
    final answer = await const MethodChannel('fotufilm/presenter')
        .invokeMapMethod<String, List<Object?>>('frameStats');
    return answer?.map((key, value) => MapEntry(key, value.cast<double>()));
  } on MissingPluginException {
    return null;
  }
}

Future<void> _flight(
    String path, EditorModel editor, GlobalKey boundary, void Function(String) log) async {
  final library = editor.library;
  final photo =
      library.folders.expand((f) => f.photos).firstWhere((p) => p.file == path);
  final image = await library.thumbnails.request(path, maxEdge: 480, wanted: () => true);
  if (image == null) throw StateError('no picture of $path');
  if (!library.open) library.toggle();
  await Future<void>.delayed(const Duration(milliseconds: 500));

  final clock = Stopwatch()..start();
  final seen = <String>[];
  String at(Rect r) => '${r.left.round()},${r.top.round()} ${r.width.round()}x${r.height.round()}';
  Rect? flying, resting;
  var jump = 0.0;
  // Every picture drawn below `root`, with whether anything over it hides it.
  void visit(Element e, bool canvas, double opacity) {
    final widget = e.widget;
    if (widget is Opacity) opacity *= widget.opacity;
    if (widget is PhotoCanvas) canvas = true;
    if (widget is PresentedLayer || widget is EnginePicture) {
      final box = e.findRenderObject();
      if (box is RenderBox && box.attached && box.hasSize) {
        final rect = MatrixUtils.transformRect(box.getTransformTo(null), Offset.zero & box.size);
        if (canvas) {
          resting = rect;
          if (opacity > 0) {
            final what = widget is PresentedLayer ? 'developed' : 'UNDEVELOPED';
            final whose = editor.active?.path == path ? 'it' : 'ANOTHER PHOTO';
            final line = 'under: $whose, $what, at ${at(rect)}';
            if (!seen.contains(line)) {
              seen.add(line);
              log('  ${clock.elapsedMilliseconds}ms $line');
            }
          }
        } else if (identical((widget as EnginePicture).image, image) && opacity > 0) {
          flying = rect;
        }
      }
      return;
    }
    e.visitChildren((child) => visit(child, canvas, opacity));
  }

  void trace(Duration _) {
    final before = flying;
    flying = null;
    boundary.currentContext!.visitChildElements((e) => visit(e, false, 1));
    if (before != null && flying == null) {
      final off = resting == null ? null : before.center - resting!.center;
      log('  ${clock.elapsedMilliseconds}ms flight ends at ${at(before)}, the photo at '
          '${resting == null ? '-' : at(resting!)}'
          '${off == null ? '' : ', off by ${off.distance.toStringAsFixed(1)} and '
              '${(before.width - resting!.width).abs().toStringAsFixed(1)} wide'}');
    }
    if (before != null && flying != null) jump = math.max(jump, (flying!.center - before.center).distance);
    if (clock.elapsedMilliseconds < 6000) {
      SchedulerBinding.instance
        ..addPostFrameCallback(trace)
        ..scheduleFrame();
    }
  }

  SchedulerBinding.instance.addPostFrameCallback(trace);
  unawaited(library.openPhotos([photo],
      handoff: LibraryHandoff(image: image, rect: const Rect.fromLTWH(420, 300, 168, 112), path: path)));
  await Future<void>.delayed(const Duration(milliseconds: 6100));
  log('  largest step between frames ${jump.toStringAsFixed(1)}');
}

/// Whether the viewer lays the detail layer over the preview now.
bool _detailShown(GlobalKey boundary) {
  var found = false;
  void visit(Element e) {
    if (e.widget case PresentedLayer(layer: 'detail')) found = true;
    e.visitChildren(visit);
  }

  boundary.currentContext!.visitChildElements(visit);
  return found;
}

Rect _viewer(GlobalKey boundary) {
  Rect? found;
  void visit(Element e) {
    if (found != null) return;
    if (e.widget is PhotoCanvas) {
      final box = e.findRenderObject()! as RenderBox;
      found = box.localToGlobal(Offset.zero) & box.size;
    }
    e.visitChildren(visit);
  }

  boundary.currentContext!.visitChildElements(visit);
  return found ?? (throw StateError('no photograph on show'));
}
