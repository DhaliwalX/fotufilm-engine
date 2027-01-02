// A development hook for scripted checks, as the iPhone app's FOTUFILM_* launch hooks are: with
// FOTUFILM_DRIVER_DIR set, the editor reads commands from <dir>/commands (one JSON object a line,
// appended) and answers each in <dir>/log. Nothing runs without the variable.
//
//   {"snapshot": "name"}            the window's pixels to <dir>/name.png
//   {"tap": [x, y]}                 a click at logical point (x, y)
//   {"hover": [x, y]}               the pointer moved there; "timed": true logs the ms to the next
//                                   develop
//   {"where": "Color"}              logs where each text reading exactly that is on screen
//                                   (left, top, width, height, in logical points)
//   {"tapText": "Color"}            a click on the middle of that text; "nth": 1 the second of
//                                   them, top to bottom
//   {"value": "params.saturation"}  logs a value of the shown edit, by its path
//   {"exportAll": "/dir", "background": true}  Export All, the next commands running meanwhile
//   {"waitExports": true}           waits until no export is queued or running
//   {"layers": true}                logs the photograph's native layers (where AppKit and
//                                   Flutter place each, its format) and writes their frames
//   {"rightTap": [x, y]}            a right-click there
//   {"drag": [x0, y0, x1, y1]}      a press, a move and a release; "touch": true as a finger
//   {"open": ["/path/photo.jpg"]}   opens photographs
//   {"stock": "gold200"}            chooses a film ("" for Normal)
//   {"filmType": "slide"}          shows one film type in the library (FilmType's name)
//   {"panel": "light"}              light (Capture or Adjust), film (Film & Lab or Negative),
//                                   print, roll, or a canvas tool
//   {"param": ["ev", 1.0]}          sets an edit parameter
//   {"profile": ["push", 1]}        sets a film control
//   {"change": {"filters": ["w81a"]}}  changes fields of the edit in one step
//   {"saveBands": "Name"}           saves the photograph's receiver bands as a set
//   {"framePlan": true}             logs the print frame's plan: what is offered and its size
//   {"probe": "/path/x.png"}       logs the first pixel as Flutter decodes it
//   {"export": ["/out.jpg", "image/jpeg"]}  exports the shown photograph with the dialog's settings
//   {"exportSettings": {"type": "image/heic", "size": "0.5", "quality": 80,
//                       "metadata": "strip", "hdr": true,
//                       "colorSpace": "srgb"}}   the Export dialog's choices
//   {"exportDir": "/dir"}           every export saves there without a panel
//   {"exportAll": "/dir"}           Export All into a folder; add "cancelAfter": ms to cancel it
//   {"exportOriginal": "/x.ARW"}    Export Original of the shown camera RAW
//   {"useLastExport": true}         File › Use Last Export Settings (into exportDir)
//   {"copyPhoto": true}             Edit › Copy Photo
//   {"open": ["/dir/x.fotufilmroundtrip"]}  opens another app's request (round_trip.dart)
//   {"saveBack": true}              File › Export to the app that sent the shown photograph
//   {"saveBackAll": true}           File › Export All to it, answering once every one is saved
//   {"roundTrips": true}            logs the open photographs that go back, and where to
//   {"select": 1}                   shows the strip's second photograph
//   {"histogram": true}           shows the histogram
//   {"wheel": [x, y, dy]}           a mouse wheel turn at (x, y)
//   {"trackpad": [x, y, dy]}        a two-finger trackpad scroll at (x, y)
//   {"zoom": 1}                     magnifies (null fits)
//   {"pan": [dx, dy]}               moves a magnified photograph
//   {"compare": true}               shows the original, as holding Space does
//   {"bench": ["ev", 30]}           drags a slider in 30 steps a frame apart and logs how long
//                                   each develop took to reach the screen, then the settle
//   {"benchOpen": "/path"}          opens a photograph: ms to its first develop, and to idle
//   {"benchFilm": "gold200"}        chooses a film: ms to its first develop, and to idle
//   {"benchDrag": ["ev", 2000]}     moves a slider every 16 ms for 2 s, as a hand does, and logs
//                                   how many develops reached the screen, then the settle
//   and the frame-rate checks (frames_driver.dart)
//   {"wait": "idle"}                answers once nothing is rendering
//   {"sample": [0.5, 0.5]}          samples the selection at a point of the shown picture
//   {"selection": {"range": 0.4}}   changes the selection
//   {"mask": true}                  shows the selection's mask
//   {"stage": 3}                    shows a pipeline stage (null the finished print)
//   {"difference": true}            shows the stage as its change from the one before
//   {"tools": true}                 logs the selection, the subjects and the pipeline's stages
//   and scanned negatives' commands (negative_driver.dart)
//   and the phone's gallery's commands (gallery_driver.dart)
//   and a scan session's commands (scan_driver.dart)
//   {"crop": "rotate"}              the crop tool: rotate, flip, corners, reset or done
//   {"cropRatio": "3:2"}            chooses the crop's aspect ratio
//   {"cropGeometry": ["straighten", 5]}  sets straighten, perspectiveV or perspectiveH
//   {"cropState": true}             logs the crop, the picture's size and the handles' window
//                                   positions (corners clockwise from top left, then edges)
//   and the editing actions' commands (editing_driver.dart)
//   and movies' commands (video_driver.dart)
//   {"library": true}               shows (or hides) the photo library
//   {"libraryAdd": "/dir", "negative": false}  adds a folder as the folder panel does, and logs
//                                   its photos once read
//   {"libraryRename": ["/dir/a.png", "b.png"]}  renames a library photo
//   {"libraryTrash": ["/dir/a.png"]}  moves library photos to the Trash
//   {"libraryOpen": "/dir/a.png"}   opens a library photo with its roll, as a double-click does
//   {"libraryRemove": "/dir"}       removes a folder from the library
//   {"libraryTiles": "/dir"}        logs a library folder's photos as its prints show them ('+'
//                                   as it prints, '!' edited), once those on show are developed
//   {"libraryExport": ["/dir/a.png"], "to": "/out"}  exports library photos without opening them,
//                                   as Export… on the chosen ones does
//   {"strip": true}                 logs the strip's photos ('*' shown, '…' waiting, '+' shown
//                                   as it prints, '!' edited, '^' chosen with others) and
//                                   whether a library photo is flying to the viewer
//   {"key": "l", "meta": false}     presses and releases a key (a letter, a digit, Enter,
//                                   Escape, Tab, Backspace, an arrow, space, =, +, -, \ or ,),
//                                   with "meta", "shift", "alt" and "ctrl" held
//   {"type": "text"}                puts text in the field that has the keys, as typing it does
//   {"focus": true}                 logs the control the keys are at (its KeyTarget's name)
//   {"focusOn": "Move crop"}        gives the keys to the control of that name
//   and the menus' and keyboard's commands (commands_driver.dart)
//   {"dialog": "settings"}          opens an app dialog (settings, plugins, support, update)
//   {"settingsPane": "filmModel"}   shows a Settings pane (general, output, filmModel)
//   {"closeDialog": true}           closes the app dialog on show
//   {"setting": ["startingFilm", "gold200"]}  sets a kept setting
//   {"checkUpdates": true}          Check for Updates…, as the app menu runs it
//   {"histogramView": "chroma"}     shows a histogram view (rgb, luma, chroma, oklab-l, oklab-ab)
//   {"windowSize": [800, 700]}      resizes the window's content
//   {"edit": true}                  logs the shown photograph's film, format and film model
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../model/app_dialogs.dart';
import '../model/band_sets.dart';
import '../model/editor.dart';
import '../model/export.dart';
import '../model/library_model.dart';
import '../ui/kit/focus.dart' show KeyTarget;
import '../ui/workspace/crop_overlay.dart';
import '../ui/workspace/histogram_panel.dart';
import '../ui/workspace/picture.dart' show PresentedLayer;
import '../ui/workspace/settings_dialog.dart';
import 'commands_driver.dart';
import 'editing_driver.dart';
import 'frames_driver.dart';
import 'gallery_driver.dart';
import 'negative_driver.dart';
import 'scan_driver.dart';
import 'video_driver.dart';

class Driver {
  Driver._(this.dir, this.editor, this.boundary);

  final Directory dir;
  final EditorModel editor;
  final GlobalKey boundary;
  int _read = 0;
  bool _busy = false;
  int _pointer = 900;

  static void start(EditorModel editor, GlobalKey boundary) {
    final path = Platform.environment['FOTUFILM_DRIVER_DIR'];
    if (path == null || path.isEmpty) return;
    final dir = Directory(path)..createSync(recursive: true);
    final driver = Driver._(dir, editor, boundary);
    driver._log('ready ${DateTime.now().millisecondsSinceEpoch}');
    Timer.periodic(const Duration(milliseconds: 250), (_) => driver._poll());
  }

  File get _commands => File('${dir.path}/commands');

  /// Where each text reading exactly `text` is drawn, top to bottom.
  List<Rect> _textsReading(String text) {
    final found = <Rect>[];
    void visit(Element element) {
      if (element.widget case Text(:final data) when data == text) {
        final box = element.findRenderObject();
        if (box is RenderBox && box.attached && box.hasSize) {
          found.add(box.localToGlobal(Offset.zero) & box.size);
        }
      }
      element.visitChildren(visit);
    }

    WidgetsBinding.instance.rootElement?.visitChildren(visit);
    return found..sort((a, b) => a.top.compareTo(b.top));
  }

  static String _rounded(Rect r) =>
      '[${r.left.round()}, ${r.top.round()}, ${r.width.round()}, ${r.height.round()}]';

  void _log(String line) =>
      File('${dir.path}/log').writeAsStringSync('$line\n', mode: FileMode.append, flush: true);

  Future<void> _poll() async {
    if (_busy || !_commands.existsSync()) return;
    final lines = _commands.readAsLinesSync();
    if (lines.length <= _read) return;
    _busy = true;
    try {
      while (_read < lines.length) {
        final line = lines[_read++].trim();
        if (line.isEmpty) continue;
        try {
          await _run(jsonDecode(line) as Map<String, dynamic>);
          _log('ok $line');
        } catch (e) {
          _log('error $line: $e');
        }
      }
    } finally {
      _busy = false;
    }
  }

  Future<void> _run(Map<String, dynamic> c) async {
    if (c['snapshot'] case final String name) {
      // Let transitions finish.
      await Future<void>.delayed(const Duration(milliseconds: 500));
      final render = boundary.currentContext!.findRenderObject() as RenderRepaintBoundary;
      final dpr = ui.PlatformDispatcher.instance.views.first.devicePixelRatio;
      final image = await render.toImage(pixelRatio: dpr);
      final png = await image.toByteData(format: ui.ImageByteFormat.png);
      File('${dir.path}/$name.png').writeAsBytesSync(png!.buffer.asUint8List());
    }
    if (c['layers'] == true) {
      await Future<void>.delayed(const Duration(milliseconds: 300));
      void visit(Element element) {
        if (element.widget case PresentedLayer(:final layer)) {
          final box = element.findRenderObject() as RenderBox?;
          if (box != null && box.attached) {
            final at = box.localToGlobal(Offset.zero);
            _log('flutter $layer [${at.dx.toStringAsFixed(1)}, ${at.dy.toStringAsFixed(1)}, '
                '${box.size.width.toStringAsFixed(1)}, ${box.size.height.toStringAsFixed(1)}]');
          }
        }
        element.visitChildren(visit);
      }
      boundary.currentContext!.visitChildElements(visit);
      final native = await const MethodChannel('fotufilm/presenter')
          .invokeMethod<List<Object?>>('describe', {'dir': dir.path});
      for (final view in native ?? const []) {
        _log('native ${jsonEncode(view)}');
      }
    }
    if (c['rightTap'] case [final num x, final num y]) {
      final at = Offset(x.toDouble(), y.toDouble());
      final id = _pointer++;
      GestureBinding.instance.handlePointerEvent(PointerAddedEvent(pointer: id, position: at, kind: PointerDeviceKind.mouse));
      GestureBinding.instance.handlePointerEvent(PointerDownEvent(pointer: id, position: at, kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton));
      await Future<void>.delayed(const Duration(milliseconds: 40));
      GestureBinding.instance.handlePointerEvent(PointerUpEvent(pointer: id, position: at, kind: PointerDeviceKind.mouse));
      await Future<void>.delayed(const Duration(milliseconds: 350));
    }
    if (c['where'] case final String text) {
      _log('where $text: ${_textsReading(text).map(_rounded).join(' ')}');
    }
    if (c['value'] case final String path) {
      Object? value = editor.edit;
      for (final key in path.split('.')) {
        value = value is Map ? value[key] : null;
      }
      _log('value $path = ${jsonEncode(value)}');
    }
    final onText = c['tapText'];
    if (onText is String) {
      final found = _textsReading(onText);
      final nth = (c['nth'] as num?)?.toInt() ?? 0;
      if (nth >= found.length) throw StateError('no text "$onText" (${found.length} on screen)');
      c = {...c, 'tap': [found[nth].center.dx, found[nth].center.dy]};
    }
    if (c['tap'] case [final num x, final num y]) {
      final at = Offset(x.toDouble(), y.toDouble());
      final id = _pointer++;
      GestureBinding.instance.handlePointerEvent(PointerAddedEvent(pointer: id, position: at, kind: PointerDeviceKind.mouse));
      GestureBinding.instance.handlePointerEvent(PointerHoverEvent(pointer: id, position: at, kind: PointerDeviceKind.mouse));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      GestureBinding.instance.handlePointerEvent(PointerDownEvent(pointer: id, position: at, kind: PointerDeviceKind.mouse, buttons: kPrimaryMouseButton));
      await Future<void>.delayed(const Duration(milliseconds: 40));
      GestureBinding.instance.handlePointerEvent(PointerUpEvent(pointer: id, position: at, kind: PointerDeviceKind.mouse));
      await Future<void>.delayed(const Duration(milliseconds: 350));
    }
    if (c['hover'] case [final num x, final num y]) {
      final at = Offset(x.toDouble(), y.toDouble());
      final renderer = editor.renderer, developed = renderer?.developed ?? 0;
      final clock = Stopwatch()..start();
      GestureBinding.instance
          .handlePointerEvent(PointerHoverEvent(position: at, kind: PointerDeviceKind.mouse));
      if (c['timed'] == true) {
        while (renderer?.developed == developed && clock.elapsedMilliseconds < 5000) {
          await Future<void>.delayed(const Duration(milliseconds: 2));
        }
        final first = clock.elapsedMilliseconds, size = renderer?.lastPreview?['width'];
        await Future<void>.delayed(const Duration(milliseconds: 1));
        while (renderer?.busy ?? false) {
          await Future<void>.delayed(const Duration(milliseconds: 2));
        }
        final last = renderer?.lastPreview;
        _log('hover $first ms at $size, idle ${clock.elapsedMilliseconds} ms '
            'at ${last?['width']} in ${last?['elapsed']} ms');
      }
    }
    if (c['drag'] case [final num x0, final num y0, final num x1, final num y1]) {
      final id = _pointer++;
      // A finger's drag scrolls what a mouse's does not: a phone's row of tabs.
      final kind = c['touch'] == true ? PointerDeviceKind.touch : PointerDeviceKind.mouse;
      var at = Offset(x0.toDouble(), y0.toDouble());
      final end = Offset(x1.toDouble(), y1.toDouble());
      GestureBinding.instance.handlePointerEvent(
          PointerDownEvent(pointer: id, position: at, kind: kind, buttons: kPrimaryMouseButton));
      for (var i = 1; i <= 12; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 16));
        final next = Offset.lerp(Offset(x0.toDouble(), y0.toDouble()), end, i / 12)!;
        GestureBinding.instance.handlePointerEvent(PointerMoveEvent(
            pointer: id, position: next, delta: next - at, kind: kind, buttons: kPrimaryMouseButton));
        at = next;
      }
      GestureBinding.instance
          .handlePointerEvent(PointerUpEvent(pointer: id, position: at, kind: kind));
    }
    if (c['probe'] case final String path) {
      // The first pixel of an image as Flutter decodes it, to see what its codec makes of tags.
      final codec = await ui.instantiateImageCodec(File(path).readAsBytesSync());
      final image = (await codec.getNextFrame()).image;
      final rgba = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
      _log('probe $path ${rgba!.buffer.asUint8List().sublist(0, 4)}');
    }
    final exporter = editor.exporter;
    if (c['exportSettings'] case final Map settings) {
      if (settings['type'] case final String type) exporter.type = type;
      if (settings['size'] case final String size) exporter.size = size;
      if (settings['quality'] case final num quality) exporter.quality = quality.round();
      if (settings['metadata'] case final String metadata) exporter.metadata = metadata;
      if (settings['colorSpace'] case final String space) exporter.colorSpace = space;
      await exporter.loadOptions();
      // Loading the options goes back to the edit's own HDR.
      if (settings['hdr'] case final bool hdr) exporter.hdr = hdr;
      final o = exporter.options;
      _log('exportOptions metadata=${o?.metadata} hdr=${o?.hdr} unavailable=${o?.unavailable} '
          'types=${exporter.types.map((t) => t.$1).toList()} batch=${exporter.batchCount}');
    }
    if (c['exportDir'] case final String dir) exporter.fixedDirectory = dir;
    if (c['select'] case final int index) editor.selectDocument(index);
    if (c['export'] case [final String path, final String type]) {
      exporter.type = type;
      _logSaved(await exporter.exportPhoto(path: path));
    }
    if (c['exportAll'] case final String dir) {
      void cancel() {
        exporter.cancel();
        for (final job in [...exporter.jobs]) {
          exporter.cancelJob(job);
        }
      }

      if (c['cancelAfter'] case final int ms) Timer(Duration(milliseconds: ms), cancel);
      final clock = Stopwatch()..start();
      // The statuses its progress showed.
      final shown = <String>[];
      final watch = Timer.periodic(const Duration(milliseconds: 10), (_) {
        final status = exporter.jobs.firstOrNull?.detail ?? editor.status;
        if (status != null && (shown.isEmpty || shown.last != status)) shown.add(status);
      });
      final export = exporter.exportAll(directory: dir).then((saved) {
        watch.cancel();
        _logSaved(saved);
        _log('exportAll ${clock.elapsedMilliseconds}ms statuses=$shown');
      });
      // In the background, the next commands run while it exports.
      if (c['background'] == true) {
        _log('exportAll started');
      } else {
        await export;
      }
    }
    if (c['waitExports'] == true) {
      while (exporter.busy) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      await Future<void>.delayed(const Duration(milliseconds: 50));
      _log('exports done');
    }
    if (c['exportOriginal'] case final String path) {
      _logSaved(await exporter.exportOriginal(path: path));
    }
    if (c['useLastExport'] == true) _logSaved(await exporter.exportWithLast());
    if (c['copyPhoto'] == true) {
      await exporter.copyPhoto();
      _log('copied error=${editor.error}');
    }
    if (c['histogram'] == true && !editor.histogramOpen) editor.toggleHistogram();
    if (c['open'] case final List paths) await editor.openPaths(paths.cast<String>());
    if (c['saveBack'] == true) _logSaved(await editor.roundTrips.save());
    if (c['saveBackAll'] == true) {
      editor.roundTrips.saveAll();
      while (exporter.busy) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      _log('saved all error=${editor.error}');
    }
    if (c['roundTrips'] == true) {
      final trips = editor.roundTrips;
      _log('roundTrips sender=${trips.sender} ${[
        for (final doc in trips.open)
          '${doc.name}${doc == editor.active ? '*' : ''} -> ${trips.of(doc)!.result}'
              '${trips.of(doc)!.saved ? ' (saved)' : ''}',
      ].join(', ')}');
    }
    if (c['stock'] case final String id) editor.chooseStock(id.isEmpty ? null : id);
    if (c['filmType'] case final String name) {
      editor.setFilmType(FilmType.values.byName(name));
      _log('films ${editor.stocks.where(editor.filmType.holds).map((s) => s['name']).join(', ')}');
    }
    if (c['panel'] case final String id) {
      editor.setPanel(Panel.byId(id)!);
    }
    if (c['param'] case [final String key, final num value]) {
      editor.setParam(key, value.toDouble());
      editor.endEdit();
    }
    if (c['profile'] case [final String field, final Object? value]) {
      editor.setProfile(field, value, grouped: false);
    }
    if (c['change'] case final Map<String, dynamic> fields) editor.change(fields);
    if (c['saveBands'] case final String name) {
      editor.bandSets.save(name, editBands(editor.edit['profile'] as Map, editor.bandSets.paper));
    }
    if (c['framePlan'] == true) {
      final plan = editor.printFrame.plan;
      _log('frame ${plan?['available']} ${plan?['configuration']?['frame']} '
          '${plan?['placement']?['size']} ${plan?['renderMedium']} ${editor.printFrame.error}');
    }
    if (c['wheel'] case [final num x, final num y, final num dy]) {
      final at = Offset(x.toDouble(), y.toDouble());
      GestureBinding.instance.handlePointerEvent(PointerScrollEvent(
          position: at, kind: PointerDeviceKind.mouse, scrollDelta: Offset(0, dy.toDouble())));
    }
    if (c['trackpad'] case [final num x, final num y, final num dy]) {
      final at = Offset(x.toDouble(), y.toDouble());
      final id = _pointer++;
      final binding = GestureBinding.instance;
      binding.handlePointerEvent(PointerPanZoomStartEvent(pointer: id, position: at));
      for (var i = 1; i <= 10; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 16));
        binding.handlePointerEvent(PointerPanZoomUpdateEvent(
            pointer: id, position: at, pan: Offset(0, -dy * i / 10), panDelta: Offset(0, -dy / 10)));
      }
      binding.handlePointerEvent(PointerPanZoomEndEvent(pointer: id, position: at));
    }
    if (c.containsKey('zoom')) editor.setZoom((c['zoom'] as num?)?.toDouble());
    if (c['pan'] case [final num dx, final num dy]) editor.panBy(Offset(dx.toDouble(), dy.toDouble()));
    if (c['compare'] case final bool on) editor.setComparing(on);
    if (c['bench'] case [final String key, final int steps]) await _bench(key, steps);
    if (c['benchOpen'] case final String path) {
      await _timed('open', () => editor.openPaths([path]));
    }
    if (c['benchFilm'] case final String id) await _timed('film $id', () async => editor.chooseStock(id));
    if (c['benchDrag'] case [final String key, final int ms]) await _benchDrag(key, ms);
    if (c['sample'] case [final num x, final num y]) {
      editor.selective.startSampling();
      await editor.selective.sample([x.toDouble(), y.toDouble()]);
    }
    if (c['selection'] case final Map changes) editor.selective.change(changes.cast());
    if (c['mask'] case final bool on) editor.selective.setShowMask(on);
    if (c['portrait'] case final Map changes) editor.portrait.change(changes.cast());
    if (c['portraitFocus'] case [final num x, final num y]) {
      await editor.portrait.focusAt([x.toDouble(), y.toDouble()]);
    }
    if (c['portraitDepth'] case final bool on) editor.portrait.setShowDepth(on);
    if (c['portraitModel'] case final String id) await editor.portrait.chooseModel(id);
    if (c['portraitState'] == true) {
      _log('portrait ${jsonEncode(editor.edit['portrait'])} shown=${jsonEncode(editor.portrait.shown)} '
          'models=${jsonEncode(editor.portrait.models)}');
    }
    if (c.containsKey('stage')) editor.pipeline.setStage((c['stage'] as num?)?.toInt());
    if (c['difference'] case final bool on) editor.pipeline.setDifference(on);
    if (c['tools'] == true) {
      final pipeline = editor.pipeline;
      _log('selective ${jsonEncode(editor.edit['selective'])} sampling=${editor.selective.sampling} '
          'mask=${editor.selective.showMask} subjects=${editor.selective.subjects}');
      _log('pipeline stage=${pipeline.stage} difference=${pipeline.difference} stages='
          '${[for (var i = 0; i < pipeline.stages.length; i++) pipeline.stageName(i)].join(', ')}');
    }
    await driveNegatives(editor, c, _log);
    await driveGallery(editor, c, _log);
    await driveScan(editor, c, _log);
    if (c['crop'] case final String action) {
      final crop = editor.crop;
      switch (action) {
        case 'rotate':
          crop.rotateLeft();
        case 'flip':
          crop.flip();
        case 'corners':
          crop.fourCorners();
        case 'reset':
          crop.reset();
        case 'done':
          crop.done();
      }
    }
    if (c['cropRatio'] case final String ratio) editor.crop.setRatio(ratio);
    if (c['cropGeometry'] case [final String key, final num value]) {
      editor.crop.setGeometry(key, value.toDouble());
      editor.endEdit();
    }
    if (c['cropState'] == true) {
      final handles = CropOverlay.surface.currentState?.handlesInWindow() ?? const [];
      final e = editor.edit;
      _log('crop showing=${editor.crop.showing} panel=${editor.panel.id} '
          'photo=${editor.photoSize.width.round()}x${editor.photoSize.height.round()} '
          'rect=${editor.view.photoRect(editor.photoSize)} '
          'rotation=${e['rotation']} flip=${e['flip']} ratio=${e['ratio']} shape=${e['cropShape']} '
          'crop=${jsonEncode(e['crop'])} undo=${editor.active?.history.past.length} '
          'handles=${[for (final h in handles) '${h.dx.round()},${h.dy.round()}'].join(' ')}');
    }
    await runFramesCommand(c, editor, boundary, _log);
    if (c['library'] case final bool open) editor.library.setOpen(open);
    if (c['libraryAdd'] case final String path) await _libraryAdd(path, c['negative'] == true);
    if (c['libraryRename'] case [final String file, final String name]) {
      final photo = _libraryPhoto(file);
      _log('renamed ${await editor.library.renamePhoto(photo, name)} ${editor.library.error ?? ''}');
    }
    if (c['libraryTrash'] case final List files) {
      final trashed = await editor.library.trashPhotos([for (final f in files) _libraryPhoto(f as String)]);
      _log('trashed ${trashed.join(', ')}');
    }
    if (c['libraryRemove'] case final String path) {
      for (final f in [...editor.library.folders]) {
        if (f.path == path) editor.library.removeFolder(f.id);
      }
    }
    if (c['libraryOpen'] case final String file) await editor.library.openPhotos([_libraryPhoto(file)]);
    if (c['libraryTiles'] case final String path) {
      final frames = editor.strip.frames;
      final folder = editor.library.folders.firstWhere((f) => f.path == path);
      String tiles() => folder.photos
          .map((p) => '${p.name}${frames.picture(p.file, edge: PhotoLibrary.thumbnailEdge) != null ? '+' : ''}'
              '${editor.library.records[p.key]?['edit'] == true ? '!' : ''}')
          .join(', ');
      // The desk's prints ask for their pictures; the log waits until no more come.
      var shown = tiles();
      for (var quiet = 0, waited = 0; quiet < 12 && waited < 600; waited++) {
        await Future<void>.delayed(const Duration(milliseconds: 250));
        final now = tiles();
        quiet = now == shown ? quiet + 1 : 0;
        shown = now;
      }
      _log('library tiles $shown');
    }
    if (c['libraryExport'] case final List files) {
      final photos = [for (final f in files) _libraryPhoto(f as String)];
      final saved = await editor.exporter.exportAll(directory: c['to'] as String?, files: [
        for (final p in photos) PhotoFile(p.name, path: p.file, negative: p.negative),
      ]);
      _log('library export ${saved?.count} ${saved?.directory} ${editor.error ?? ''}');
    }
    if (c['strip'] == true) {
      final frames = editor.strip.frames;
      _log('strip ${editor.strip.items.map((i) => '${i.name}${i.doc == editor.active && i.doc != null ? '*' : ''}${i.waiting ? '…' : ''}'
          '${frames.picture(i.path) != null ? '+' : ''}${frames.edited(i) ? '!' : ''}'
          '${editor.selection.isChosenPath(i.path) ? '^' : ''}').join(', ')}'
          '${editor.library.handoff != null ? ' (handoff)' : ''}');
    }
    if (c['type'] case final String text) {
      final field = FocusManager.instance.primaryFocus?.context?.findAncestorStateOfType<EditableTextState>();
      field?.userUpdateTextEditingValue(
          TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length)),
          SelectionChangedCause.keyboard);
      if (field == null) _log('no text field has the keys');
    }
    if (c['focus'] == true) {
      final node = FocusManager.instance.primaryFocus;
      final target = node?.context?.findAncestorWidgetOfExactType<KeyTarget>();
      // Unnamed, a control is read by its own text.
      String? text;
      void find(Element e) {
        if (text != null) return;
        if (e.widget case Text(:final data?)) text = data;
        e.visitChildren(find);
      }
      if (target?.label == null) node?.context?.visitChildElements(find);
      _log('focus ${target?.label ?? target?.value ?? text ?? '- ${node?.context?.widget.runtimeType} ${node?.context?.findAncestorWidgetOfExactType<StatefulWidget>().runtimeType} ${[node?.rect.left, node?.rect.top, node?.rect.width, node?.rect.height].map((v) => v?.round()).join(',')}'}');
    }
    if (c['focusOn'] case final String label) {
      // The keys go to the control of that name, as Tab would take them there.
      FocusNode? found;
      void visit(Element e) {
        if (found != null) return;
        if (e.widget case KeyTarget(label: final l) when l == label) {
          void inner(Element f) {
            if (found != null) return;
            // Inside the detector, its own node is the nearest.
            if (f.widget is ExcludeSemantics) found = Focus.maybeOf(f);
            f.visitChildren(inner);
          }
          e.visitChildren(inner);
        }
        e.visitChildren(visit);
      }
      boundary.currentContext!.visitChildElements(visit);
      found?.requestFocus();
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    if (c['key'] case final String name) {
      await _key(name,
          meta: c['meta'] == true, shift: c['shift'] == true, alt: c['alt'] == true, ctrl: c['ctrl'] == true);
    }
    if (c['setting'] case [final String key, final Object? value]) editor.settings.set(key, value);
    if (c['settingsPane'] case final String pane) {
      SettingsDialog.pane = SettingsPane.values.byName(pane);
      if (editor.dialogs.open == AppDialog.settings) editor.dialogs.close();
      editor.dialogs.request(AppDialog.settings);
    }
    // The editing dialogs (copySettings, savePreset, presets) open from editing_driver.dart.
    if (c['dialog'] case final String name) {
      final dialog = AppDialog.values.where((d) => d.name == name).firstOrNull;
      if (dialog != null) editor.dialogs.request(dialog);
    }
    if (c['closeDialog'] == true) editor.dialogs.close();
    if (c['checkUpdates'] == true) await editor.updates.check();
    if (c['histogramView'] case final String view) HistogramPanel.view.value = view;
    if (c['windowSize'] case [final num w, final num h]) {
      await const MethodChannel('fotufilm/window')
          .invokeMethod('setContentSize', [w.toDouble(), h.toDouble()]);
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    if (c['edit'] == true) {
      final e = editor.edit;
      _log('edit stock=${e['stock']} format=${e['format']} halationModel=${e['halationModel']} '
          'profile=${jsonEncode(e['profile'])}');
    }
    if (c['wait'] == 'idle') {
      final deadline = DateTime.now().add(const Duration(seconds: 120));
      await Future<void>.delayed(const Duration(milliseconds: 400));
      while (editor.busy && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    }
    await runEditingCommand(c, editor, boundary, _log);
    await runVideoCommand(c, editor, boundary, _log);
    await runCommandsCommand(c, editor, _log, key: _hold);
    await WidgetsBinding.instance.endOfFrame;
  }

  void _logSaved(SavedExport? saved) => _log(saved == null
      ? 'saved nothing error=${editor.error}'
      : 'saved ${saved.path} (${saved.filename}) count=${saved.count} error=${editor.error}');

  Future<void> _libraryAdd(String path, bool negative) async {
    final library = editor.library..setOpen(true);
    final id = library.addFolder(path, negative: negative);
    final folder = id == null ? null : library.folderById(id);
    while (folder != null && folder.status == 'scanning') {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    _log('library ${folder?.name}: ${folder?.photos.map((p) => p.path).join(', ')} ${folder?.error ?? ''}');
  }

  LibraryPhoto _libraryPhoto(String file) => editor.library.folders
      .expand((f) => f.photos)
      .firstWhere((p) => p.file == file, orElse: () => throw StateError('$file is not in the library.'));

  /// A key by its name: its physical and logical keys and the character it types.
  static (PhysicalKeyboardKey, LogicalKeyboardKey, String?) _keyNamed(String name) {
    final lower = name.length == 1 ? name : name.toLowerCase();
    return switch (lower) {
      'enter' => (PhysicalKeyboardKey.enter, LogicalKeyboardKey.enter, null),
      'escape' => (PhysicalKeyboardKey.escape, LogicalKeyboardKey.escape, null),
      'tab' => (PhysicalKeyboardKey.tab, LogicalKeyboardKey.tab, null),
      'backspace' => (PhysicalKeyboardKey.backspace, LogicalKeyboardKey.backspace, null),
      'arrowright' => (PhysicalKeyboardKey.arrowRight, LogicalKeyboardKey.arrowRight, null),
      'arrowleft' => (PhysicalKeyboardKey.arrowLeft, LogicalKeyboardKey.arrowLeft, null),
      'arrowdown' => (PhysicalKeyboardKey.arrowDown, LogicalKeyboardKey.arrowDown, null),
      'arrowup' => (PhysicalKeyboardKey.arrowUp, LogicalKeyboardKey.arrowUp, null),
      'space' || ' ' => (PhysicalKeyboardKey.space, LogicalKeyboardKey.space, ' '),
      '=' => (PhysicalKeyboardKey.equal, LogicalKeyboardKey.equal, '='),
      '+' => (PhysicalKeyboardKey.equal, LogicalKeyboardKey.add, '+'),
      '-' => (PhysicalKeyboardKey.minus, LogicalKeyboardKey.minus, '-'),
      '\\' => (PhysicalKeyboardKey.backslash, LogicalKeyboardKey.backslash, '\\'),
      ',' => (PhysicalKeyboardKey.comma, LogicalKeyboardKey.comma, ','),
      _ when RegExp(r'^[a-zA-Z]$').hasMatch(lower) => (
          PhysicalKeyboardKey(0x00070004 + lower.toLowerCase().codeUnitAt(0) - 0x61),
          LogicalKeyboardKey(lower.toLowerCase().codeUnitAt(0)),
          lower.toLowerCase(),
        ),
      _ when RegExp(r'^[0-9]$').hasMatch(lower) => (
          PhysicalKeyboardKey(lower == '0' ? 0x00070027 : 0x0007001d + int.parse(lower)),
          LogicalKeyboardKey(lower.codeUnitAt(0)),
          lower,
        ),
      _ => throw ArgumentError('No key $name'),
    };
  }

  /// A key event through the focus tree, as the keyboard's arrive.
  static void _send(KeyEvent event) {
    // The focus tree still takes key messages, which is how the engine's keys reach it.
    // ignore: deprecated_member_use
    final handler = ServicesBinding.instance.keyEventManager.keyMessageHandler;
    HardwareKeyboard.instance.handleKeyEvent(event);
    // ignore: deprecated_member_use
    handler?.call(KeyMessage([event], null));
  }

  static Duration get _now => Duration(milliseconds: DateTime.now().millisecondsSinceEpoch);

  /// A key held down, or let go.
  Future<void> _hold(String name, {required bool down}) async {
    final (physical, logical, character) = _keyNamed(name);
    _send(down
        ? KeyDownEvent(physicalKey: physical, logicalKey: logical, character: character, timeStamp: _now)
        : KeyUpEvent(physicalKey: physical, logicalKey: logical, timeStamp: _now));
    await Future<void>.delayed(const Duration(milliseconds: 100));
  }

  /// A key pressed and released with the modifiers named held.
  Future<void> _key(String name,
      {bool meta = false, bool shift = false, bool alt = false, bool ctrl = false}) async {
    final (physical, logical, character) = _keyNamed(name);
    final modifiers = [
      if (meta) (PhysicalKeyboardKey.metaLeft, LogicalKeyboardKey.metaLeft),
      if (ctrl) (PhysicalKeyboardKey.controlLeft, LogicalKeyboardKey.controlLeft),
      if (alt) (PhysicalKeyboardKey.altLeft, LogicalKeyboardKey.altLeft),
      if (shift) (PhysicalKeyboardKey.shiftLeft, LogicalKeyboardKey.shiftLeft),
    ];
    for (final (p, l) in modifiers) {
      _send(KeyDownEvent(physicalKey: p, logicalKey: l, timeStamp: _now));
    }
    _send(KeyDownEvent(physicalKey: physical, logicalKey: logical, character: character, timeStamp: _now));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    _send(KeyUpEvent(physicalKey: physical, logicalKey: logical, timeStamp: _now));
    for (final (p, l) in modifiers.reversed) {
      _send(KeyUpEvent(physicalKey: p, logicalKey: l, timeStamp: _now));
    }
    await Future<void>.delayed(const Duration(milliseconds: 200));
  }

  /// Times an action to its first develop on screen and to idle (thumbnails and all).
  Future<void> _timed(String name, Future<void> Function() action) async {
    final renderer = editor.renderer!;
    final before = renderer.developed;
    final clock = Stopwatch()..start();
    await action();
    final acted = clock.elapsedMilliseconds;
    while (renderer.developed == before && clock.elapsedMilliseconds < 60000) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    final first = clock.elapsedMilliseconds;
    await Future<void>.delayed(const Duration(milliseconds: 300));
    while (editor.busy && clock.elapsedMilliseconds < 120000) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    // The background waits 250 ms after a settle before it starts; that wait is not work.
    _log('bench $name action=${acted}ms firstDevelop=${first}ms idle=${clock.elapsedMilliseconds}ms');
  }

  /// A slider moved a step every frame for `ms`, as a dragging hand: how many develops reached the
  /// screen while it moved, and how long the full-size develop took after it was let go.
  Future<void> _benchDrag(String key, int ms) async {
    final renderer = editor.renderer!;
    final start = (editor.edit['params'] as Map)[key] as num? ?? 0;
    final before = renderer.developed;
    final clock = Stopwatch()..start();
    var steps = 0;
    while (clock.elapsedMilliseconds < ms) {
      steps++;
      editor.setParam(key, start + (steps % 60) / 60);
      await Future<void>.delayed(const Duration(milliseconds: 16));
    }
    final shown = renderer.developed - before;
    final settle = Stopwatch()..start();
    editor.endEdit();
    await Future<void>.delayed(const Duration(milliseconds: 1));
    while (renderer.busy) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    _log('bench drag $key ${ms}ms steps=$steps develops=$shown '
        'fps=${(shown * 1000 / ms).toStringAsFixed(1)} settle=${settle.elapsedMilliseconds}ms');
    editor.undo();
  }

  /// A slider dragged a step a frame: each step's time until a develop for it (or a newer one)
  /// is on screen, then the time from release until the full-size develop is.
  Future<void> _bench(String key, int steps) async {
    final renderer = editor.renderer!;
    final latencies = <int>[];
    // The engine's own time for each develop shown, beside the time to the screen.
    final engine = <int>[], gpu = <int>[];
    final start = (editor.edit['params'] as Map)[key] as num? ?? 0;
    for (var i = 1; i <= steps; i++) {
      final before = renderer.developed;
      final clock = Stopwatch()..start();
      editor.setParam(key, start + i / steps);
      while (renderer.developed == before && clock.elapsedMilliseconds < 5000) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
      latencies.add(clock.elapsedMilliseconds);
      engine.add(((renderer.lastPreview?['elapsed'] as num?) ?? 0).round());
      gpu.add(((renderer.lastPreview?['renderMilliseconds'] as num?) ?? 0).round());
      await WidgetsBinding.instance.endOfFrame;
    }
    final settle = Stopwatch()..start();
    editor.endEdit();
    await Future<void>.delayed(const Duration(milliseconds: 1));
    while (renderer.busy) {
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    settle.stop();
    latencies.sort();
    engine.sort();
    gpu.sort();
    final shown = renderer.lastPreview;
    final size = '${shown?['width']}x${shown?['height']} on ${shown?['backend']}';
    _log('bench $key steps=$steps engine=${engine[steps ~/ 2]}ms render=${gpu[steps ~/ 2]}ms '
        'at $size median=${latencies[steps ~/ 2]}ms '
        'p90=${latencies[(steps * .9).floor().clamp(0, steps - 1)]}ms max=${latencies.last}ms '
        'settle=${settle.elapsedMilliseconds}ms');
    editor.undo();
  }
}
