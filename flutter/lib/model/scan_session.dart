// A scan session: a camera tethered over USB, or over the network when none is on USB, its live
// view, and its focus driven a step at a time, for scanning rolls of film into a folder the
// person chose. It starts from the library's Scan button and covers the library while it is
// open. The camera is the engine's
// (`cameraList`, `cameraOpen`, `cameraFrame`, `cameraFocus`, `cameraMagnify`,
// `cameraFocusPoint`, `cameraCapture`, `cameraClose`); this keeps what the view shows and what
// the person asked. A frame that is captured is saved into the folder as the camera's own file
// and shown as the positive the engine's negative reading makes of it, developed on Vogel.
import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';

import '../engine/engine.dart';
import 'edit.dart';
import 'editor.dart';
import 'library_files.dart' show isFolder;
import 'negative_document.dart';
import 'renderer.dart' show decodePng;

/// Where the session stands with its camera.
enum ScanCamera {
  /// Looking for one: none is connected, or several are and none is chosen.
  searching,
  connecting,

  /// Its live view is showing.
  live,

  /// It could not be connected or it stopped; [ScanSession.problem] says why.
  failed,
}

/// A live-view picture with how sharp it is.
class ScanFrame {
  const ScanFrame(this.image, this.sharpness, this.best);
  final ui.Image image;

  /// How sharp the middle of the picture is, in the engine's measure; null when not measured.
  final double? sharpness;

  /// The sharpest the live view has been since the mark was last cleared.
  final double? best;
}

/// A frame captured in this session: its file in the folder, and its positive once developed.
class ScanCapture {
  ScanCapture(this.path, {this.merged = 0});

  /// The camera's file, saved into the session's folder; of a pixel shift series, the picture
  /// merged from its frames.
  final String path;

  /// How many frames of a pixel shift series the picture was merged from; 0 for a picture the
  /// camera took as one.
  final int merged;

  String get name => path.substring(path.lastIndexOf('/') + 1);

  /// The frame as a positive: null while it is developed, and when it could not be.
  ui.Image? positive;

  /// Whether the positive is still being developed.
  bool developing = true;

  /// Why there is no positive.
  String? problem;
}

/// How far one press of Near or Far drives the lens, in the lens's own smallest steps.
enum FocusStep {
  fine(1, 'Fine'),
  medium(8, 'Medium'),
  coarse(64, 'Coarse');

  const FocusStep(this.steps, this.label);
  final int steps;
  final String label;
}

class ScanSession extends ChangeNotifier {
  ScanSession(this.editor) {
    // The session lives over the library: leaving the library ends it, unless it was left to
    // look at a captured frame in the editor, which the session waits for.
    editor.library.addListener(() {
      if (open && !editing && !editor.library.open) close();
    });
  }

  final EditorModel editor;

  static const _folderKey = 'scan.folder';
  static const _addressKey = 'scan.cameraAddress';
  static const _stripKey = 'scan.stripHeight';

  /// The height of the strip of captured frames: as it starts, and the least it is dragged to.
  static const stripHeightAtFirst = 132.0, stripHeightLeast = 72.0;

  /// How tall the person made the strip of captured frames. The view keeps it within its room.
  double get stripHeight =>
      math.max(stripHeightLeast, editor.settings.get<num>(_stripKey)?.toDouble() ?? stripHeightAtFirst);

  /// Sets the strip's height as it is dragged, and keeps it once the drag ends (`keep`); null
  /// is the height it starts with.
  void setStripHeight(double? height, {bool keep = true}) {
    _stripDragged = height == null ? null : math.max(stripHeightLeast, height);
    if (keep) {
      editor.settings.set(_stripKey, _stripDragged);
      _stripDragged = null;
    }
    notifyListeners();
  }

  /// The strip's height while it is being dragged.
  double? get stripHeightDragged => _stripDragged;
  double? _stripDragged;

  /// How often the cameras are looked for while none is connected.
  static const searchEvery = Duration(seconds: 1);

  /// Whether this build's engine tethers cameras.
  bool get available => !kIsWeb && editor.engine?.capabilities['cameraScan'] == true;

  bool open = false;

  /// The folder the rolls are scanned into.
  String? folder;

  ScanCamera camera = ScanCamera.searching;

  /// The cameras connected now, while none is chosen.
  List<({String id, String name})> cameras = const [];

  /// The connected camera's name, how it is reached ('usb' or 'network'), and what its live
  /// view can do.
  String? cameraName;
  String? connection;
  int magnifications = 0;
  bool movesFocusPoint = false;

  /// Whether the connected camera is reached over the network: Wi-Fi or Ethernet.
  bool get overNetwork => connection == 'network';

  /// Where the person said a camera on the network is, for one that is not found by itself.
  String? get cameraAddress {
    final said = editor.settings.get<String>(_addressKey)?.trim() ?? '';
    return said.isEmpty ? null : said;
  }

  /// Says where a camera on the network is; nothing forgets it.
  void setCameraAddress(String? address) {
    final said = address?.trim() ?? '';
    if (said == (cameraAddress ?? '')) return;
    editor.settings.set(_addressKey, said.isEmpty ? null : said);
    _set(() {});
    _look();
  }

  /// Why the camera is not showing its live view.
  String? problem;

  /// Whether the connected camera takes pictures when told to.
  bool canCapture = false;

  /// Whether a picture is being taken and fetched.
  bool get capturing => _capturing;
  bool _capturing = false;

  /// The frames captured in this session, the newest last.
  List<ScanCapture> captures = const [];

  /// Whether the person has gone to the editor to look at a captured frame. The session waits
  /// for them with its camera connected, its live view at rest.
  bool editing = false;

  /// The long edge of a captured frame's positive.
  static const positiveEdge = 1600;

  /// The newest live-view picture; it changes thirty times a second, so the picture and the
  /// sharpness meter listen here rather than to the session.
  final frame = ValueNotifier<ScanFrame?>(null);

  FocusStep step = FocusStep.fine;

  /// The lens's place in its own steps from where the session found it, or from where it was
  /// last marked: negative nearer, positive farther.
  int position = 0;

  /// The end of the lens's travel it last reached: -1 near, 1 far, 0 neither.
  int limit = 0;

  /// Whether the lens is being driven.
  bool get driving => _driving;

  /// The live view's magnification, 0 the whole picture, and where it is centred.
  int magnification = 0;
  ({double x, double y}) point = (x: .5, y: .5);

  /// The camera the session is on, and one that failed and is not tried again by itself.
  String? _cameraId, _refused;

  /// Counts the sessions and connections, so a loop of an older one stops; and the times the
  /// live view was put to rest and woken, so a live view of before the rest stops.
  int _run = 0, _viewRun = 0;
  Timer? _search;
  bool _driving = false;
  int _owed = 0;
  double? _best;

  /// What the picture showing shows, as the camera names it, with its size.
  String? _showing;

  void _set(VoidCallback change) {
    change();
    notifyListeners();
  }

  Future<EngineReply> _call(String method, [Map<String, dynamic> params = const {}, bool view = false]) {
    final engine = editor.engine!;
    return engine is CameraCalls
        ? (engine as CameraCalls).callCamera(method, params, view: view)
        : engine.callAside(method, params);
  }

  // ── Starting and ending ───────────────────────────────────────────────────────────────────

  /// Scan…: asks for the folder to scan the rolls into, then opens the session there.
  Future<void> start() async {
    if (!available || open) return;
    final String? chosen;
    try {
      chosen = await getDirectoryPath(
          confirmButtonText: 'Scan Here', initialDirectory: editor.settings.get<String>(_folderKey));
    } catch (e) {
      editor.library.showError('The folder could not be chosen: $e');
      return;
    }
    if (chosen != null) begin(chosen);
  }

  /// Opens the session on `path`, and looks for a camera.
  void begin(String path) {
    if (!available) return;
    final normal = path.length > 1 && path.endsWith('/') ? path.substring(0, path.length - 1) : path;
    editor.settings.set(_folderKey, normal);
    _run++;
    _set(() {
      open = true;
      folder = normal;
      camera = ScanCamera.searching;
      cameras = const [];
      problem = null;
      _refused = null;
    });
    _look();
    _search = Timer.periodic(searchEvery, (_) => _look());
  }

  /// Chooses another folder for the rolls; the camera stays as it is.
  Future<void> chooseFolder() async {
    final chosen = await getDirectoryPath(confirmButtonText: 'Scan Here', initialDirectory: folder);
    if (chosen == null || !open) return;
    editor.settings.set(_folderKey, chosen);
    _set(() => folder = chosen);
  }

  /// Ends the session: the live view stops and the camera is let go.
  Future<void> close() async {
    if (!open) return;
    _run++;
    _search?.cancel();
    _search = null;
    final connected = _cameraId != null;
    _cameraId = null;
    final shown = captures, into = folder;
    _set(() {
      open = false;
      camera = ScanCamera.searching;
      cameraName = null;
      connection = null;
      cameras = const [];
      problem = null;
      canCapture = false;
      _capturing = false;
      captures = const [];
      editing = false;
    });
    _showNothing();
    if (shown.isNotEmpty && into != null) _shelve(into);
    // The files stay in the folder; their pictures are the session's.
    scheduleMicrotask(() {
      for (final capture in shown) {
        capture.positive?.dispose();
        capture.positive = null;
      }
    });
    if (connected) {
      try {
        await _call('cameraClose');
      } catch (_) {
        // The camera was already gone.
      }
    }
  }

  void _showNothing() {
    final shown = frame.value;
    frame.value = null;
    _best = null;
    _showing = null;
    // After this frame: the picture may be painted once more.
    if (shown != null) scheduleMicrotask(shown.image.dispose);
  }

  // ── The camera ────────────────────────────────────────────────────────────────────────────

  bool _looking = false;

  /// Lists the cameras while none is connected. The only one connected is taken at once;
  /// with several, the person chooses.
  Future<void> _look() async {
    if (!open || _looking || camera == ScanCamera.connecting || camera == ScanCamera.live) return;
    _looking = true;
    final run = _run;
    try {
      // Cameras on the network are listed only while none is on USB; an address the person
      // gave is one more place they are looked for.
      final address = cameraAddress;
      final reply = await _call('cameraList', {'address': ?address});
      if (run != _run) return;
      final found = [
        for (final item in (reply.json['cameras'] as List?) ?? const [])
          (id: (item as Map)['id'] as String, name: item['name'] as String),
      ];
      // A camera that was refused is tried again once it has been unplugged or switched over.
      if (_refused != null && !found.any((c) => c.id == _refused)) _refused = null;
      if (!listEquals(found, cameras)) _set(() => cameras = found);
      if (found.length == 1 && found.first.id != _refused) await connect(found.first.id);
    } catch (e) {
      if (run == _run) _set(() => problem = '$e');
    } finally {
      _looking = false;
    }
  }

  /// Connects a listed camera and shows its live view.
  Future<void> connect(String id) async {
    if (!open || camera == ScanCamera.connecting) return;
    final run = ++_run;
    _set(() {
      camera = ScanCamera.connecting;
      cameraName = cameras.where((c) => c.id == id).firstOrNull?.name;
      connection = null;
      problem = null;
    });
    try {
      final reply = await _call('cameraOpen', {'id': id});
      if (run != _run) {
        // The session ended while the camera was answering.
        if (!open) unawaited(_call('cameraClose').catchError((_) => EngineReply(null, null)));
        return;
      }
      _cameraId = id;
      _refused = null;
      _set(() {
        camera = ScanCamera.live;
        cameraName = reply.json['name'] as String? ?? cameraName;
        connection = reply.json['connection'] as String?;
        magnifications = (reply.json['magnifications'] as num?)?.toInt() ?? 0;
        movesFocusPoint = reply.json['focusPoint'] == true;
        canCapture = reply.json['capture'] == true;
        magnification = 0;
        // Where the camera's focus area is, which is where its magnifier looks.
        point = switch (reply.json['point']) {
          [final num x, final num y] => (x: x.toDouble().clamp(0.0, 1.0), y: y.toDouble().clamp(0.0, 1.0)),
          _ => (x: .5, y: .5),
        };
        position = 0;
        limit = 0;
      });
      unawaited(_view(run));
    } catch (e) {
      if (run == _run) _fail(id, '$e');
    }
  }

  /// Try Again, after a camera failed.
  void retry() {
    final id = _refused;
    _refused = null;
    _set(() {
      camera = ScanCamera.searching;
      problem = null;
    });
    if (id != null && cameras.any((c) => c.id == id)) {
      connect(id);
    } else {
      _look();
    }
  }

  void _fail(String id, String why) {
    _refused = id;
    _cameraId = null;
    _showNothing();
    _set(() {
      camera = ScanCamera.failed;
      problem = why;
    });
  }

  /// Decodes a live-view picture; tests draw their own.
  @visibleForTesting
  Future<ui.Image> Function(Uint8List jpeg) decode = _decode;

  static Future<ui.Image> _decode(Uint8List jpeg) async {
    final codec = await ui.instantiateImageCodec(jpeg);
    try {
      return (await codec.getNextFrame()).image;
    } finally {
      codec.dispose();
    }
  }

  /// The live view: each picture as the camera has a new one, until the session or the camera
  /// ends.
  Future<void> _view(int run) async {
    var sequence = 0;
    final id = _cameraId!;
    final viewRun = ++_viewRun;
    while (run == _run && viewRun == _viewRun) {
      final EngineReply reply;
      try {
        reply = await _call('cameraFrame', {'after': sequence, 'waitMs': 250}, true);
      } catch (e) {
        if (run == _run) {
          unawaited(_call('cameraClose').catchError((_) => EngineReply(null, null)));
          _fail(id, '$e');
        }
        return;
      }
      if (run != _run || viewRun != _viewRun) return;
      final jpeg = reply.bytes('jpeg');
      sequence = (reply.json['sequence'] as num?)?.toInt() ?? sequence;
      if (jpeg == null) continue;
      final ui.Image image;
      try {
        image = await decode(jpeg);
      } catch (_) {
        continue;
      }
      if (run != _run || viewRun != _viewRun) {
        image.dispose();
        return;
      }
      final sharpness = (reply.json['sharpness'] as num?)?.toDouble();
      // Sharpness compares only between pictures of one view: magnified, moved or at another
      // size, the sharpest is looked for afresh.
      final view = '${reply.json['view']} ${image.width}x${image.height}';
      if (view != _showing) {
        _showing = view;
        _best = null;
      }
      if (sharpness != null && sharpness > (_best ?? 0)) _best = sharpness;
      final shown = frame.value;
      frame.value = ScanFrame(image, sharpness, _best);
      shown?.image.dispose();
    }
  }

  // ── Focus ─────────────────────────────────────────────────────────────────────────────────

  bool get _live => open && !editing && camera == ScanCamera.live;

  void setStep(FocusStep value) => _set(() => step = value);

  /// Near and Far: one press drives the lens the chosen step, `times` over, nearer when
  /// `direction` is negative.
  void nudge(int direction, {int times = 1}) => drive(direction.sign * step.steps * times);

  /// Drives the lens by its own steps, farther when positive. Presses made while it moves are
  /// added up and driven together.
  Future<void> drive(int steps) async {
    if (!_live || steps == 0) return;
    _owed += steps;
    if (_driving) return;
    _driving = true;
    notifyListeners();
    final run = _run;
    try {
      while (_owed != 0 && run == _run) {
        final now = _owed;
        _owed = 0;
        final reply = await _call('cameraFocus', {'steps': now});
        if (run != _run) return;
        final ended = reply.json['limit'] == true;
        _set(() {
          position += now;
          limit = ended ? now.sign : 0;
        });
        // Nothing more that way: what was pressed meanwhile is dropped.
        if (ended && _owed.sign == now.sign) _owed = 0;
      }
    } catch (e) {
      _owed = 0;
      if (run == _run) _set(() => problem = '$e');
    } finally {
      _driving = false;
      if (run == _run) notifyListeners();
    }
  }

  /// Marks where the lens is as zero, to count steps from here.
  void markPosition() => _set(() => position = 0);

  /// Forgets the sharpest reading, so the meter measures against what comes next.
  void clearBest() {
    _best = null;
    final shown = frame.value;
    if (shown != null) frame.value = ScanFrame(shown.image, shown.sharpness, shown.sharpness);
  }

  /// Dismisses a focus drive's message.
  void dismissProblem() {
    if (camera == ScanCamera.live) _set(() => problem = null);
  }

  /// Shows the whole picture (0) or magnifies the live view in the camera.
  Future<void> magnify(int level) async {
    if (!_live || level < 0 || level > magnifications || level == magnification) return;
    final before = magnification;
    _set(() => magnification = level);
    // Sharpness reads differently at each magnification.
    clearBest();
    try {
      await _call('cameraMagnify', {'level': level});
    } catch (e) {
      _set(() {
        magnification = before;
        problem = '$e';
      });
    }
  }

  /// Centres the magnified view on a point of the whole picture, 0 to 1 across and down.
  Future<void> focusOn(double x, double y) async {
    if (!_live || !movesFocusPoint) return;
    final before = point;
    _set(() => point = (x: x.clamp(0.0, 1.0), y: y.clamp(0.0, 1.0)));
    clearBest();
    try {
      await _call('cameraFocusPoint', {'x': point.x, 'y': point.y});
    } catch (e) {
      _set(() {
        point = before;
        problem = '$e';
      });
    }
  }

  // ── Capture ───────────────────────────────────────────────────────────────────────────────

  /// Puts the frames captured into `folder` in the library, which the session gives way to:
  /// the library folder that holds them is read again, and a folder the library does not have
  /// is added to it as negatives.
  void _shelve(String into) {
    if (!isFolder(into)) return;
    final library = editor.library;
    final holder = library.folders
        .where((folder) => into == folder.path || into.startsWith('${folder.path}/'))
        .firstOrNull;
    if (holder == null) {
      library.addFolder(into, negative: true);
    } else {
      if (holder.path == into) library.markNegative(holder.id, true);
      unawaited(library.scan(holder));
    }
  }

  /// Takes a picture as the camera is set and the lens stands, saves the camera's file into
  /// the folder, and develops its positive. The live view comes back by itself.
  Future<void> capture() => _take();

  /// Whether the last frame can be taken again ([retake]).
  bool get canRetake => _live && canCapture && !_capturing && captures.isNotEmpty;

  /// Takes the picture again in the place of the last frame: the frame's file goes to the
  /// Trash once the camera has taken the new one, which has its name and its place in the
  /// strip. Of a pixel shift series, the merged picture and its frames.
  Future<void> retake() async {
    if (canRetake) await _take(replace: captures.last);
  }

  Future<void> _take({ScanCapture? replace}) async {
    final into = folder;
    if (!_live || !canCapture || _capturing || into == null) return;
    final run = _run;
    _set(() {
      _capturing = true;
      problem = null;
    });
    try {
      final reply = await _call('cameraCapture', {'folder': into, 'replace': ?replace?.path});
      if (run != _run) return;
      final files = [for (final file in (reply.json['files'] as List?) ?? const []) file as String];
      if (files.isEmpty) throw FotufilmException('The camera sent no picture.');
      // A camera set to shift its sensor took a series, which came back merged into one picture.
      final series = reply.json['pixelShift'];
      final merged = series is Map && series['frames'] is List ? (series['frames'] as List).length : 0;
      // A raw with a JPEG is one frame: the raw is the one developed.
      final frame = ScanCapture(
          files.firstWhere((file) => !_isJpeg(file), orElse: () => files.first),
          merged: merged);
      // A frame that could not be moved out of the way stays, with the retake after it.
      final replaced = replace != null && reply.json['replaced'] == true && captures.contains(replace);
      _set(() => captures = replaced
          ? [for (final capture in captures) identical(capture, replace) ? frame : capture]
          : [...captures, frame]);
      if (replaced) {
        // The frame's picture is the session's, like those of a session that ends.
        final old = replace.positive;
        replace.positive = null;
        scheduleMicrotask(() => old?.dispose());
      }
      unawaited(_develop(frame, run));
    } catch (e) {
      if (run == _run) _set(() => problem = '$e');
    } finally {
      if (run == _run) _set(() => _capturing = false);
    }
  }

  static bool _isJpeg(String path) {
    final lower = path.toLowerCase();
    return lower.endsWith('.jpg') || lower.endsWith('.jpeg');
  }

  /// Opens a captured frame in the editor, with the session's other frames in the editor's
  /// strip as its roll. The session waits: its camera stays connected and its live view rests
  /// until [resume].
  Future<void> edit(ScanCapture frame) async {
    if (!open || editing || editor.exporting || !captures.contains(frame)) return;
    _viewRun++;
    _set(() => editing = true);
    editor.library.setOpen(false);
    await editor.strip.openRoll([
      for (final capture in captures) PhotoFile(capture.name, path: capture.path, negative: true),
    ], shown: frame.path);
  }

  /// Back to scanning: the session shows again as it was left, and its live view wakes.
  void resume() {
    if (!open || !editing || editor.exporting) return;
    final run = _run;
    _set(() => editing = false);
    // The library closed means the session ended: it is opened before anything asks.
    editor.library.setOpen(true);
    if (run == _run && camera == ScanCamera.live && _cameraId != null) unawaited(_view(run));
  }

  /// Decodes a developed positive; tests draw their own.
  @visibleForTesting
  Future<ui.Image> Function(Uint8List png) decodePositive = decodePng;

  /// Whether this build has the Vogel renderer, which develops the positives.
  bool get _hasVogel => editor.renderEngines.any((engine) => engine['id'] == 'vogel');

  /// A negative's edit as Vogel reads one, whichever renderer the editor is on: printed for
  /// the screen, with the balance and the separation Vogel starts a measured scan with.
  Json _onVogel(Json edit, Json? scan) {
    if (editor.isVogelEngine) return edit;
    final negative = edit['negative'] as Json?;
    if (negative == null || edit['stock'] == null) return edit;
    final measured = readsModel(negative);
    // A frame read by itself separates its colours as Vogel starts one; a roll's is the roll's.
    final alone = negative['roll'] == null && negative['crosstalk'] == 1;
    return {
      ...edit,
      'medium': 'screen',
      'mediumFollowsFilm': false,
      'negative': {
        ...negative,
        if (measured && alone && negative['scanLight'] != 'rgb' && measuredCamera(scan))
          'crosstalk': 0.25,
        if (measured) 'balanceStrength': negative['balanceStrength'] ?? defaultBalanceStrength,
      },
    };
  }

  /// Develops a captured frame's positive: the engine reads the file small as a negative, and
  /// prints it as a new frame of its roll would open, without grain or halation.
  Future<void> _develop(ScanCapture frame, int run) async {
    final engine = editor.engine!;
    int? handle;
    String? why;
    ui.Image? image;
    try {
      if (!_hasVogel) {
        throw FotufilmException('This build has no Vogel renderer to develop a positive with.');
      }
      final read = await engine.callAside(
          'importPath', {'path': frame.path, 'negative': true, 'proxyEdge': positiveEdge});
      handle = (read.json['handle'] as num).toInt();
      if (run != _run) return;
      final scan = read.json['negative'] as Json?;
      final start = editor.keptEdits
          .startingEdit(read.json['identity'] as String?, editor.edit['stock'] as String?, quiet: true);
      final edit =
          _onVogel(editor.negatives.openingEdit(frame.path, start, scan, look: true), scan);
      final stock = edit['stock'] as String?;
      final request = {
        ...renderRequest(
          catalogue: editor.catalogue,
          handle: handle,
          edit: thumbnailEdit(edit, stock),
          stock: editor.stockById(stock),
          maxEdge: positiveEdge,
          draft: true,
        ),
        'original': false,
        'renderEngine': 'vogel',
      };
      // A develop the editor's own renderer cancelled for a newer one is asked for again.
      for (var attempt = 0; attempt < 6 && image == null && run == _run; attempt++) {
        try {
          final bytes = (await engine.call('render', request)).bytes('preview');
          if (bytes == null) throw FotufilmException('The engine developed no picture.');
          image = await decodePositive(bytes);
        } on FotufilmCancelled {
          await Future<void>.delayed(const Duration(milliseconds: 120));
        }
      }
      if (image == null && run == _run) why = 'The positive could not be developed just now.';
    } catch (e) {
      why = '$e';
    } finally {
      if (handle != null) {
        unawaited(
            engine.call('release', {'handle': handle}).catchError((_) => EngineReply(null, null)));
      }
    }
    if (run != _run) {
      image?.dispose();
      return;
    }
    frame
      ..positive = image
      ..problem = image == null ? why : null
      ..developing = false;
    notifyListeners();
  }

  @override
  void dispose() {
    _run++;
    _search?.cancel();
    for (final capture in captures) {
      capture.positive?.dispose();
    }
    frame.value?.image.dispose();
    frame.dispose();
    super.dispose();
  }
}
