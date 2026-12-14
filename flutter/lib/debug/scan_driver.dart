// The driver's commands for a scan session (driver.dart). With FOTUFILM_TETHER_SIMULATOR=1 the
// engine lists a simulated camera, so a session can be checked without one:
//
//   {"scan": "/path/to/folder"}        opens a session on a folder (null ends it)
//   {"scan": true}                     logs where the session stands
//   {"scanConnect": "Simulated"}       connects the listed camera whose name holds the text
//   {"scanAddress": "192.168.1.20"}    says where a camera on the network is (null forgets it)
//   {"scanFocus": -8}                  drives the lens by its steps, farther when positive
//   {"scanStep": "medium"}             chooses the step of Near and Far
//   {"scanNudge": 1}                   presses Far (1) or Near (-1)
//   {"scanMagnify": 2}                 magnifies the live view (0 the whole picture)
//   {"scanPositive": true}             shows the live view as a positive, or as the camera sends it
//   {"scanReadFilm": true}             reads the film's colour again from the live view
//   {"scanLight": "screen"}            says what light is behind the film: white, screen, halogen, rgb
//   {"scanWith": "generic"}            says what takes the scan: generic, or null for the camera's own
//   {"scanPoint": [0.25, 0.5]}         centres the magnifier on a point of the picture
//   {"scanMark": true}                 counts the lens's steps from here
//   {"scanArea": [[.1,.1],[.9,.1],[.9,.9],[.1,.9]]}  sets the picture area picked on the live
//                                      view (null clears it; true opens or closes its corners)
//   {"scanCapture": true}              takes a picture, saves it and waits for its positive
//   {"scanRetake": true}               takes the last frame again, in its place
//   {"scanCapture": "begin"}           takes a picture without waiting for it
//   {"scanSeries": 3}                  waits for a pixel shift series being captured to have this
//                                      many frames; "merging" for its merge, "done" for its end
//   {"scanFilm": "portra-400"}         reads the session's frames as a film (null: Automatic)
//   {"scanMove": [0, "left"]}          turns or flips a frame: left, right, mirror, upsideDown
//   {"scanPreview": 0}                 shows a frame large over the strip (null hides it)
//   {"scanShow": 0}                    shows a frame in the live view's place (null: the live view)
//                                      and waits for the editor to have it open
//   {"scanZoom": 1}                    magnifies the frame shown (null fits it)
//   {"scanCrop": true}                 opens the crop on the frame shown, false closes it, and
//                                      a shape ("1:1") opens it with that shape
//   {"scanMedium": "screen"}           prints the frame shown on a medium (null: its film's own)
//   {"scanKeepMedium": "screen"}       keeps a medium for the session's frames ("film": each
//                                      film's own)
//   {"scanWatch": "crop"}              toggles the crop on the frame shown ("show" shows the
//                                      first frame, "live" the live view) and logs, for each
//                                      picture the window draws in the next second, when it
//                                      came and how wide and how opaque the frame's bar was
//   {"scanEdit": 0}                    opens a captured frame in the editor; the session waits
//   {"scanBack": true}                 comes back to the session from the editor
//   {"scanStrip": 220}                 makes the strip of captured frames this tall (null resets)
import 'dart:async';

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../model/crop.dart' show FrameMove;
import '../model/editor.dart';
import '../model/scan_session.dart';
import '../ui/workspace/scan/scan_session_view.dart' show shownBarKey;

Future<void> driveScan(EditorModel editor, Map<String, dynamic> c, void Function(String) log) async {
  final scan = editor.scan;

  /// Waits for the live view to show a picture newer than the one showing.
  Future<void> settle() async {
    final shown = scan.frame.value;
    final deadline = DateTime.now().add(const Duration(seconds: 3));
    while (identical(scan.frame.value, shown) && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  if (c.containsKey('scan') && c['scan'] != true) {
    if (c['scan'] case final String folder) {
      if (!editor.library.open) editor.library.setOpen(true);
      scan.begin(folder);
      // The only camera connected is taken by itself; one on the network takes longer to find.
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      while (scan.open && scan.camera != ScanCamera.failed && scan.frame.value == null &&
          scan.cameras.length < 2 && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    } else {
      await scan.close();
    }
  }
  if (c.containsKey('scanAddress')) scan.setCameraAddress(c['scanAddress'] as String?);
  if (c['scanConnect'] case final String name) {
    final camera = scan.cameras.where((camera) => camera.name.contains(name)).firstOrNull;
    if (camera != null) {
      await scan.connect(camera.id);
      await settle();
    }
  }
  if (c['scanStep'] case final String step) scan.setStep(FocusStep.values.byName(step));
  if (c['scanFocus'] case final int steps) {
    await scan.drive(steps);
    await settle();
  }
  if (c['scanNudge'] case final int direction) {
    scan.nudge(direction);
    while (scan.driving) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    await settle();
  }
  if (c['scanMagnify'] case final int level) {
    await scan.magnify(level);
    await settle();
  }
  if (c['scanPoint'] case [final num x, final num y]) {
    await scan.focusOn(x.toDouble(), y.toDouble());
    await settle();
  }
  if (c['scanMark'] == true) scan.markPosition();
  if (c['scanPositive'] case final bool on) scan.setLivePositive(on);
  if (c['scanReadFilm'] == true) scan.readFilmAgain();
  if (c['scanLight'] case final String light) scan.setScanLight(light);
  if (c.containsKey('scanWith')) scan.setScannedWith(c['scanWith'] as String?);
  // A capture begun and not waited for, so that a series can be looked at as it comes.
  if (c['scanCapture'] == 'begin') {
    unawaited(scan.capture());
    await Future<void>.delayed(const Duration(milliseconds: 50));
  }
  if (c['scanSeries'] case final Object wanted) {
    final deadline = DateTime.now().add(const Duration(seconds: 120));
    bool short() => wanted == 'merging'
        ? scan.merging == null
        : wanted == 'done'
            ? true
            : scan.seriesFrames < (wanted as num);
    while (scan.capturing && short() && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    while (wanted == 'done' &&
        scan.captures.any((capture) => capture.developing) &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    log('scan series capturing ${scan.capturing} frames ${scan.seriesFrames} merging ${scan.merging}');
  }
  if (c['scanCapture'] == true || c['scanRetake'] == true) {
    // A capture says how far along it is: each picture at each quarter of it, a pixel shift
    // series by its frames and then its merge.
    var said = '';
    void series() {
      if (!scan.capturing) return;
      final now = scan.merging != null
          ? 'merging ${scan.seriesFrames} frames ${(scan.merging! * 100).round()}%'
          : scan.seriesFrames >= scan.receiving && scan.receiving > 0
              ? 'frame ${scan.seriesFrames}'
              : scan.receiving > 0
                  ? 'receiving ${scan.receiving} ${(scan.received * 4).floor() * 25}%'
                  : 'taking';
      if (now != said) log('scan series ${said = now}');
    }

    scan.addListener(series);
    try {
      await (c['scanRetake'] == true ? scan.retake() : scan.capture());
    } finally {
      scan.removeListener(series);
    }
    if (scan.captureProblem != null) log('scan capture failed: ${scan.captureProblem}');
    final deadline = DateTime.now().add(const Duration(seconds: 60));
    while (scan.captures.any((capture) => capture.developing) && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }
  /// Waits for the positives being developed again.
  Future<void> developed() async {
    final deadline = DateTime.now().add(const Duration(seconds: 60));
    while (scan.captures.any((capture) => capture.developing || capture.refreshing) &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  if (c.containsKey('scanArea')) {
    final area = c['scanArea'];
    if (area == true) {
      scan.toggleArea();
    } else if (area is List && area.length == 4) {
      scan.setArea([
        for (final point in area)
          Offset(((point as List)[0] as num).toDouble(), (point[1] as num).toDouble()),
      ]);
    } else {
      scan.clearArea();
    }
    await Future<void>.delayed(const Duration(milliseconds: 300));
    await developed();
  }
  if (c.containsKey('scanFilm')) {
    scan.setFilm(c['scanFilm'] as String?);
    await developed();
    log('scan film=${scan.film} frames=${scan.captures.map((capture) => capture.film).join(',')}');
  }
  if (c['scanMove'] case [final int at, final String move] when at >= 0 && at < scan.captures.length) {
    scan.move(scan.captures[at], FrameMove.values.byName(move));
    await developed();
  }
  if (c.containsKey('scanPreview')) {
    final at = c['scanPreview'];
    scan.preview(at is int && at >= 0 && at < scan.captures.length ? scan.captures[at] : null);
    await Future<void>.delayed(const Duration(milliseconds: 300));
  }
  if (c.containsKey('scanShow')) {
    final at = c['scanShow'];
    scan.show(at is int && at >= 0 && at < scan.captures.length ? scan.captures[at] : null);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    // The frame is opened behind the session, and its picture developed for the room it has.
    final deadline = DateTime.now().add(const Duration(seconds: 30));
    while (scan.shown != null &&
        scan.lookedAt?.preview == null &&
        DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }
  if (c.containsKey('scanZoom') && scan.lookedAt != null) {
    editor.setZoom((c['scanZoom'] as num?)?.toDouble());
    await Future<void>.delayed(const Duration(milliseconds: 600));
  }
  if (c.containsKey('scanCrop') && scan.lookedAt != null) {
    final wanted = c['scanCrop'];
    if ((wanted != false) != editor.crop.showing) scan.toggleCrop();
    if (wanted is String) editor.crop.setRatio(wanted);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    await developed();
  }
  if (c['scanKeepMedium'] case final String medium) {
    scan.setSessionMedium(medium);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    await developed();
  }
  if (c.containsKey('scanMedium') && scan.lookedAt != null) {
    scan.setMedium(c['scanMedium'] as String?);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    await developed();
  }
  if (c['scanWatch'] case final String what) {
    final clock = Stopwatch()..start();
    final seen = <String>[];
    var watching = true;
    void note(Duration _) {
      if (!watching) return;
      final context = shownBarKey.currentContext;
      final box = context?.findRenderObject() as RenderBox?;
      final shows = context?.findAncestorWidgetOfExactType<FadeTransition>()?.opacity.value;
      seen.add(box == null || !box.hasSize
          ? '${clock.elapsedMilliseconds}:-'
          : '${clock.elapsedMilliseconds}:${box.size.width.round()}'
              '@${shows?.toStringAsFixed(2)}');
      SchedulerBinding.instance.addPostFrameCallback(note);
      SchedulerBinding.instance.scheduleFrame();
    }

    SchedulerBinding.instance.addPostFrameCallback(note);
    switch (what) {
      case 'crop':
        scan.toggleCrop();
      case 'show':
        if (scan.captures.isNotEmpty) scan.show(scan.captures.first);
      default:
        scan.show(null);
    }
    SchedulerBinding.instance.scheduleFrame();
    await Future<void>.delayed(const Duration(milliseconds: 1000));
    watching = false;
    log('scan watch $what ${seen.join(' ')}');
  }
  if (c['scanEdit'] case final int at when at >= 0 && at < scan.captures.length) {
    await scan.edit(scan.captures[at]);
  }
  if (c['scanBack'] == true) {
    scan.resume();
    await settle();
  }
  if (c.containsKey('scanStrip')) scan.setStripHeight((c['scanStrip'] as num?)?.toDouble());
  if (c.keys.any((key) => key.startsWith('scan'))) {
    final frame = scan.frame.value;
    log('scan available ${scan.available} open ${scan.open} folder ${scan.folder} '
        'camera ${scan.camera.name} ${scan.cameraName} over ${scan.connection} cameras ${[for (final c in scan.cameras) c.name]} '
        'picture ${frame == null ? null : '${frame.image.width}x${frame.image.height}'} '
        'sharpness ${frame?.sharpness?.toStringAsFixed(2)} best ${frame?.best?.toStringAsFixed(2)} '
        'position ${scan.position} limit ${scan.limit} step ${scan.step.name} '
        'magnification ${scan.magnification}/${scan.magnifications} '
        'point ${scan.point.x.toStringAsFixed(2)},${scan.point.y.toStringAsFixed(2)} '
        'problem ${scan.problem} '
        'positive ${scan.livePositive ? 'on' : 'off'} ${scan.showsPositive ? 'shown' : 'not shown'} '
        'light ${scan.scanLight} with ${scan.scannedWith ?? 'auto'} '
        'kept medium ${scan.sessionMedium} on ${[for (final c in scan.captures) c.edit?['medium']]} '
        'area ${scan.selectingArea ? 'picking ' : ''}${scan.area == null ? null : [for (final p in scan.area!) '${p.dx.toStringAsFixed(3)},${p.dy.toStringAsFixed(3)}']} '
        'in ${scan.positiveTook?.inMilliseconds} ms problem ${scan.positiveProblem} '
        'captures ${[
      for (final capture in scan.captures)
        '${capture.name} ${capture.developing ? 'developing' : capture.positive == null ? 'no positive: ${capture.problem}' : '${capture.positive!.width}x${capture.positive!.height}'}'
    ]} shown ${scan.shown?.name} editing ${scan.editing} strip ${scan.stripHeight.round()}');
    final looked = scan.lookedAt;
    if (scan.shown != null) {
      log('scan looking at ${looked == null ? 'nothing yet' : looked.path.split('/').last} '
          'picture ${looked?.preview != null} of ${looked?.shownSize} '
          'viewer ${editor.view.viewer.width.round()}x${editor.view.viewer.height.round()} '
          'zoom ${editor.view.zoom ?? 'fit'} scale ${editor.scale.toStringAsFixed(3)} '
          'crop ${editor.crop.showing ? 'open' : 'closed'} ${looked?.edit['ratio']} ${looked?.edit['crop']} '
          'medium ${scan.medium}${scan.mediumMatchesFilm ? ' (film)' : ''} of ${[for (final m in scan.media) m.id]} '
          'documents ${[for (final doc in editor.documents) doc.path.split('/').last]}');
    }
  }
}
