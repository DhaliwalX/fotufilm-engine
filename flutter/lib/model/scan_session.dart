// A scan session: a camera tethered over USB, or over the network when none is on USB, its live
// view, and its focus driven a step at a time, for scanning rolls of film into a folder the
// person chose. It starts from the library's Scan button and covers the library while it is
// open. The camera is the engine's
// (`cameraList`, `cameraOpen`, `cameraFrame`, `cameraFocus`, `cameraMagnify`,
// `cameraFocusPoint`, `cameraCapture`, `cameraClose`); this keeps what the view shows and what
// the person asked. A frame that is captured is saved into the folder as the camera's own file
// and shown as the positive the engine's negative reading makes of it, developed on Vogel.
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';

import '../engine/engine.dart';
import 'crop.dart' show FrameMove, movedEdit;
import 'crop_geometry.dart';
import 'edit.dart';
import 'editor.dart';
import 'library_files.dart' show isFolder, listFolder;
import 'library_model.dart' show naturalKey, rawExtensions;
import 'negative_document.dart';
import 'negatives.dart' show negativeExtensions;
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

/// A frame of the session's folder: one captured in this session, or a picture that was in the
/// folder already (`earlier`). Its file, and its positive once developed.
class ScanCapture {
  ScanCapture(this.path, {this.merged = 0, this.earlier = false});

  /// Whether the picture was in the folder before the session: its positive is developed when
  /// the strip first shows it.
  final bool earlier;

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

  /// What the editor keeps the frame's edit under, and how the engine read its scan.
  String? identity;
  Json? scan;

  /// The edit its positive is developed with, as the editor opens the frame: null until the
  /// frame is first read.
  Json? edit;

  /// The film it is read as, once it is read.
  String? get film => edit?['stock'] as String?;

  /// Whether its positive is being developed again, for an edit that changed.
  bool refreshing = false;

  /// How the positive showing is yet to be moved, for a turn or a flip its next develop
  /// brings: flipped left for right (`mirrored`), then turned `turns` quarters to the left.
  int turns = 0;
  bool mirrored = false;

  /// The positive's shape as it shows, width over height; null without one.
  double? get shape {
    final image = positive;
    if (image == null) return null;
    return turns.isOdd ? image.height / image.width : image.width / image.height;
  }

  void _moved(FrameMove move) {
    switch (move) {
      case FrameMove.left:
        turns = (turns + 1) % 4;
      case FrameMove.right:
        turns = (turns + 3) % 4;
      case FrameMove.mirror:
        turns = (4 - turns) % 4;
        mirrored = !mirrored;
      case FrameMove.upsideDown:
        turns = (4 - turns + 2) % 4;
        mirrored = !mirrored;
    }
  }

  /// Counts the changes to [edit], so a develop knows the edit it developed is still the one.
  int _version = 0;
  bool _inDevelop = false;

  /// Whether its positive has been asked for.
  bool _asked = false;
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
    editor.editListeners.add(_edited);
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
  List<({String id, String name, String? connection})> cameras = const [];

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

  /// Of a capture that is a pixel shift series: how many of its frames have come from the
  /// camera, 0 while the capture is not known to be one.
  int get seriesFrames => _seriesFrames;
  int _seriesFrames = 0;

  /// How far along the merge of the series' frames is, 0 to 1; null while they are coming.
  double? get merging => _merging;
  double? _merging;

  /// Which of a capture's pictures is coming from the camera, from 1; 0 before the first, as
  /// the camera exposes.
  int get receiving => _receiving;
  int _receiving = 0;

  /// How much of that picture has come, 0 to 1.
  double get received => _received;
  double _received = 0;

  /// Why the last capture failed, until it is dismissed or the next is taken.
  String? captureProblem;

  void dismissCaptureProblem() => _set(() => captureProblem = null);

  /// What the host says of a capture as it goes: `{stage: "exposing"}`, `{stage: "receiving",
  /// picture, progress}` as each picture comes from the camera, and of a pixel shift series
  /// `{stage: "frames", frames}` as each frame has come, then `{stage: "merging", frames,
  /// progress}`.
  void _progress(Map<String, dynamic> report) {
    double part() => ((report['progress'] as num?)?.toDouble() ?? 0).clamp(0.0, 1.0);
    final stage = report['stage'];
    final frames = (report['frames'] as num?)?.toInt() ?? _seriesFrames;
    final merging = stage == 'merging' ? part() : null;
    final receiving = stage == 'receiving' ? (report['picture'] as num?)?.toInt() ?? _receiving : _receiving;
    final received = stage == 'receiving' ? part() : _received;
    if (frames == _seriesFrames && merging == _merging && receiving == _receiving && received == _received) {
      return;
    }
    _set(() {
      _seriesFrames = frames;
      _merging = merging;
      _receiving = receiving;
      _received = received;
    });
  }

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

  /// Counts the strips of frames shown: a session's, and another folder's within it. Work on a
  /// frame is dropped once its strip is gone; a camera that connects again leaves it be.
  int _strip = 0;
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

  Future<EngineReply> _call(String method,
      [Map<String, dynamic> params = const {},
      bool view = false,
      void Function(Map<String, dynamic> progress)? onProgress]) {
    final engine = editor.engine!;
    return engine is CameraCalls
        ? (engine as CameraCalls).callCamera(method, params, view: view, onProgress: onProgress)
        : engine.callAside(method, params);
  }

  // ── Starting and ending ───────────────────────────────────────────────────────────────────

  /// Scan…: asks for the folder to scan the rolls into, then opens the session there.
  Future<void> start() async {
    if (!available || open) return;
    final String? chosen;
    try {
      // A roll is scanned into a folder of its own, often one made there and then.
      chosen = await getDirectoryPath(
          confirmButtonText: 'Scan Here',
          initialDirectory: editor.settings.get<String>(_folderKey),
          canCreateDirectories: true);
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
    _strip++;
    // Another folder is another roll: its frames are the strip's, and its film is found afresh.
    if (normal != folder) {
      _leaveFolder();
      _film = null;
    }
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
    _list(normal);
    unawaited(_showFolder(normal, _strip));
  }

  /// Chooses another folder for the rolls; the camera stays as it is. The strip shows the
  /// frames of the folder chosen.
  Future<void> chooseFolder() async {
    final chosen = await getDirectoryPath(
        confirmButtonText: 'Scan Here', initialDirectory: folder, canCreateDirectories: true);
    if (chosen == null || !open || chosen == folder) return;
    editor.settings.set(_folderKey, chosen);
    _leaveFolder();
    _set(() => folder = chosen);
    _list(chosen);
    await _showFolder(chosen, _strip);
  }

  /// The strip's frames go, for another folder's: a folder the session added frames to is in
  /// the library from here on.
  void _leaveFolder() {
    final shown = captures, from = folder;
    _strip++;
    _waiting.clear();
    captures = const [];
    previewed = null;
    this.shown = null;
    _lookChanged();
    if (from != null && shown.any((capture) => !capture.earlier)) _shelve(from);
    // The files stay in the folder; their pictures are the session's.
    scheduleMicrotask(() {
      for (final capture in shown) {
        capture.positive?.dispose();
        capture.positive = null;
      }
    });
  }

  /// Lists the pictures a folder holds that can be frames of a roll, in the order of their
  /// names; tests say what is there.
  @visibleForTesting
  Future<List<String>> Function(String folder) listFrames = framesIn;

  /// The scans directly in `folder`, by name as a person counts ("Roll 12 9" before "Roll 12
  /// 10"): a raw's JPEG is the raw's frame, and the frames of merged pixel shift series, in
  /// their own folder below, are not the roll's.
  static Future<List<String>> framesIn(String folder) async {
    String kind(String name) => name.substring(name.lastIndexOf('.') + 1).toLowerCase();
    String stem(String name) => name.substring(0, name.lastIndexOf('.'));
    final names = [
      for (final row in await listFolder(folder, recursive: false))
        if (row.$1.contains('.') && negativeExtensions.contains(kind(row.$1))) row.$1,
    ];
    final raws = {
      for (final name in names)
        if (rawExtensions.contains(kind(name))) stem(name),
    };
    final frames = [
      for (final name in names)
        if (rawExtensions.contains(kind(name)) || !raws.contains(stem(name))) name,
    ]..sort((a, b) => naturalKey(a).compareTo(naturalKey(b)));
    return [for (final name in frames) '$folder/$name'];
  }

  /// Puts the pictures already in the folder at the start of the strip, before those the
  /// session captures. Their positives are developed as the strip shows them ([need]).
  Future<void> _showFolder(String into, int run) async {
    List<String> found;
    try {
      found = await listFrames(into);
    } catch (_) {
      // A folder that is not there yet has no frames.
      return;
    }
    if (run != _strip || folder != into || found.isEmpty) return;
    final have = {for (final capture in captures) capture.path};
    final earlier = [
      for (final path in found)
        if (!have.contains(path)) ScanCapture(path, earlier: true),
    ];
    if (earlier.isNotEmpty) _set(() => captures = [...earlier, ...captures]);
  }

  /// The frames whose positives the strip has asked for, the last asked first: those in view.
  final _waiting = <ScanCapture>[];
  bool _working = false;

  /// The strip shows `frame`: a picture that was in the folder is developed now, one at a time
  /// so the camera's own frames are not kept waiting.
  void need(ScanCapture frame) {
    if (!open || frame._asked || !captures.contains(frame)) return;
    frame._asked = true;
    _waiting.add(frame);
    unawaited(_work());
  }

  Future<void> _work() async {
    if (_working) return;
    _working = true;
    final run = _strip;
    try {
      while (_waiting.isNotEmpty && run == _strip) {
        final frame = _waiting.removeLast();
        if (captures.contains(frame)) await _develop(frame, run);
      }
    } finally {
      _working = false;
      // A session begun while this one's last frame was developed has frames waiting too.
      if (_waiting.isNotEmpty) unawaited(_work());
    }
  }

  /// Ends the session: the live view stops and the camera is let go.
  Future<void> close() async {
    if (!open) return;
    _run++;
    _strip++;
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
      captureProblem = null;
      positiveProblem = null;
      canCapture = false;
      _capturing = false;
      captures = const [];
      previewed = null;
      this.shown = null;
      editing = false;
      selectingArea = false;
    });
    _editedSoon?.cancel();
    _lookChanged();
    _showNothing();
    if (_liveFilm != null) _closeLive();
    _waiting.clear();
    // A folder the session added frames to is in the library from here on.
    if (shown.any((capture) => !capture.earlier) && into != null) _shelve(into);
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
    showsPositive = false;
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
      // The cameras on USB and those on the network; an address the person gave is one more
      // place they are looked for.
      final address = cameraAddress;
      final reply = await _call('cameraList', {'address': ?address});
      if (run != _run) return;
      final found = [
        for (final item in (reply.json['cameras'] as List?) ?? const [])
          (
            id: (item as Map)['id'] as String,
            name: item['name'] as String,
            connection: item['connection'] as String?,
          ),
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
    // The film is read anew for a view that begins: it may be another roll by now.
    _liveFilm = null;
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
      // As a positive where that is wanted and can be had, else as the camera sends it.
      // The engine is some while in reading a film for the first time: until it has, the
      // pictures show as the camera sends them, and none waits for it.
      ui.Image? image;
      if (livePositive && positiveProblem == null) {
        if (_liveFilm == _liveFilmWanted) {
          image = await _livePositiveOf(jpeg);
        } else {
          unawaited(_readFilm(jpeg));
        }
      }
      showsPositive = image != null;
      if (image == null) {
        try {
          image = await decode(jpeg);
        } catch (_) {
          continue;
        }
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

  // ── The live view as a positive ──────────────────────────────────────────────────────────

  static const _positiveKey = 'scan.livePositive';

  /// Whether this build can show the live view as a positive: the engine converts each of
  /// the camera's pictures as it comes, on Vogel (`negativeLiveConfigure`, `negativeLiveFrame`,
  /// `negativeLiveClose`).
  bool get canShowPositive => editor.engine is LiveViewCalls && _hasVogel;

  /// Whether the live view shows the film as a positive rather than as the camera sees it.
  bool get livePositive => canShowPositive && (editor.settings.get<bool>(_positiveKey) ?? true);

  void setLivePositive(bool on) {
    if (!canShowPositive || on == livePositive) return;
    editor.settings.set(_positiveKey, on);
    _liveFilm = null;
    positiveProblem = null;
    if (!on) _closeLive();
    notifyListeners();
  }

  /// Why the live view is not the positive that was asked for; it then shows as the camera
  /// sends it, until the positive is asked for again.
  String? positiveProblem;

  void dismissPositiveProblem() => _set(() => positiveProblem = null);

  /// Reads the film's colour again from the live view as it stands: after the film was put
  /// in, or changed for another.
  void readFilmAgain() {
    if (!livePositive) return;
    _liveFilm = null;
    if (positiveProblem != null) _set(() => positiveProblem = null);
  }

  /// The film the live view is read as: the session's, else the one its roll is on.
  String get _liveFilmWanted =>
      _film ?? captures.where((capture) => capture.film != null).lastOrNull?.film ?? '';

  /// The film the engine's live conversion was last set up for; null before it is, and when
  /// the film is to be read again. The engine reads the film's colour from the first picture
  /// it is given after it is set up, and keeps it for the pictures that follow.
  String? _liveFilm;

  /// How long the engine took over the last positive it made; null before the first.
  Duration? positiveTook;

  /// Whether the picture now shown is the engine's positive.
  bool showsPositive = false;

  /// Makes a picture of the engine's pixels; tests draw their own.
  @visibleForTesting
  Future<ui.Image> Function(Uint8List rgba, int width, int height) decodePixels = _decodePixels;

  static Future<ui.Image> _decodePixels(Uint8List rgba, int width, int height) {
    final done = Completer<ui.Image>();
    ui.decodeImageFromPixels(rgba, width, height, ui.PixelFormat.rgba8888, done.complete);
    return done.future;
  }

  /// Whether the engine is being set up for a film, which one picture at a time does.
  bool _readingFilm = false;

  /// Sets the engine's live conversion up for the film wanted and has it read the film's
  /// colour from `jpeg`; the pictures after are its positives.
  Future<void> _readFilm(Uint8List jpeg) async {
    final engine = editor.engine;
    if (_readingFilm || engine is! LiveViewCalls) return;
    final live = engine as LiveViewCalls;
    final film = _liveFilmWanted, run = _run;
    _readingFilm = true;
    try {
      await live.callLiveView('negativeLiveClose');
      await live.callLiveView('negativeLiveConfigure', {
        'format': 'rgba8',
        'colorSpace': 'srgb',
        'toneMode': 'smooth',
        // Read under the session's light, as its frames are.
        'edit': {
          'negative': {
            'scanLight': scanLight,
            'camera': ?scannedWith,
            // Measured inside the picture area picked on it, as its frames are.
            'area': ?(area == null ? null : cropJson(area!)),
          },
        },
        if (film.isNotEmpty) 'stock': film,
      });
      await live.callLiveView('negativeLiveCalibrate', const {}, jpeg);
      // Asked for again or ended meanwhile, it is read again or let go.
      if (run == _run && open && livePositive && film == _liveFilmWanted) _liveFilm = film;
    } catch (e) {
      if (run == _run && open) _set(() => positiveProblem = '$e');
    } finally {
      _readingFilm = false;
    }
  }

  /// A live-view picture as a positive; null when the engine could not make one, which
  /// [positiveProblem] then says.
  Future<ui.Image?> _livePositiveOf(Uint8List jpeg) async {
    final engine = editor.engine;
    if (engine is! LiveViewCalls) return null;
    try {
      final began = Stopwatch()..start();
      final reply = await (engine as LiveViewCalls).callLiveView('negativeLiveFrame', const {}, jpeg);
      positiveTook = began.elapsed;
      final pixels = reply.bytes('frame');
      final width = (reply.json['width'] as num?)?.toInt() ?? 0;
      final height = (reply.json['height'] as num?)?.toInt() ?? 0;
      if (pixels == null || width <= 0 || height <= 0 || pixels.length < width * height * 4) {
        throw FotufilmException('The engine made no positive of the live view.');
      }
      return await decodePixels(pixels, width, height);
    } catch (e) {
      _liveFilm = null;
      if (open) _set(() => positiveProblem = '$e');
      return null;
    }
  }

  /// Lets the engine's live conversion go; it is set up again when a picture next needs it.
  void _closeLive() {
    _liveFilm = null;
    final engine = editor.engine;
    if (engine is LiveViewCalls) {
      unawaited((engine as LiveViewCalls)
          .callLiveView('negativeLiveClose')
          .catchError((_) => EngineReply(null, null)));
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

  /// A folder chosen to scan into is in the library's list from then on, as negatives, unless
  /// a folder of the library already holds it.
  void _list(String folder) {
    if (!isFolder(folder)) return;
    final library = editor.library;
    if (library.folders.any((held) => folder == held.path || folder.startsWith('${held.path}/'))) return;
    library.addFolder(folder, negative: true);
  }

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

  /// Whether the last frame can be taken again ([retake]): one captured in this session, not
  /// a picture the folder already had.
  bool get canRetake =>
      _live && canCapture && !_capturing && captures.isNotEmpty && !captures.last.earlier;

  /// The frames captured in this session, without the pictures the folder already had.
  List<ScanCapture> get captured => [
        for (final capture in captures)
          if (!capture.earlier) capture,
      ];

  /// Takes the picture again in the place of the last frame: the frame's file goes to the
  /// Trash once the camera has taken the new one, which has its name and its place in the
  /// strip. Of a pixel shift series, the merged picture and its frames.
  Future<void> retake() async {
    if (canRetake) await _take(replace: captures.last);
  }

  Future<void> _take({ScanCapture? replace}) async {
    final into = folder;
    if (!_live || !canCapture || _capturing || into == null) return;
    // The corners on show are the picture area the frame is measured in.
    if (selectingArea) toggleArea();
    final run = _run;
    _set(() {
      _capturing = true;
      _seriesFrames = 0;
      _merging = null;
      _receiving = 0;
      _received = 0;
      problem = null;
      captureProblem = null;
      // The camera shows the whole picture again once it has taken one.
      magnification = 0;
      // A frame being looked at gives way to the live view: the next frame is to be set up.
      shown = null;
    });
    _lookChanged();
    try {
      final reply = await _call('cameraCapture', {'folder': into, 'replace': ?replace?.path}, false,
          (report) {
        if (run == _run && _capturing) _progress(report);
      });
      // A picture taken as the folder was changed is in the folder it was taken for.
      if (run != _run || folder != into) return;
      final files = [for (final file in (reply.json['files'] as List?) ?? const []) file as String];
      if (files.isEmpty) throw FotufilmException('The camera sent no picture.');
      // A camera set to shift its sensor took a series, which came back merged into one picture.
      final series = reply.json['pixelShift'];
      final merged = series is Map && series['frames'] is List ? (series['frames'] as List).length : 0;
      // A raw with a JPEG is one frame: the raw is the one developed.
      final frame = ScanCapture(
          files.firstWhere((file) => !_isJpeg(file), orElse: () => files.first),
          merged: merged)
        .._asked = true;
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
        if (identical(previewed, replace)) previewed = frame;
        if (identical(shown, replace)) shown = frame;
        _replaced(replace.path);
      }
      unawaited(_develop(frame, _strip));
    } catch (e) {
      if (run == _run) _set(() => captureProblem = '$e');
    } finally {
      if (run == _run) {
        _set(() {
          _capturing = false;
          _seriesFrames = 0;
          _merging = null;
          _receiving = 0;
          _received = 0;
        });
      }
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
    _lookSoon?.cancel();
    if (editor.crop.showing) editor.crop.done();
    _set(() {
      editing = true;
      // Back to Scanning is back to the live view.
      shown = null;
    });
    // A frame the session opened to show is the editor's from here on.
    _lookOpened = null;
    editor.library.setOpen(false);
    final files = [
      for (final capture in captures) PhotoFile(capture.name, path: capture.path, negative: true),
    ];
    // After an opening the session had begun, so the same frame is not opened twice.
    _lookWork = _lookWork.then((_) => editor.strip.openRoll(files, shown: frame.path));
    await _lookWork;
  }

  /// Back to scanning: the session shows again as it was left, and its live view wakes.
  void resume() {
    if (!open || !editing || editor.exporting) return;
    final run = _run;
    _set(() => editing = false);
    // The library closed means the session ended: it is opened before anything asks.
    editor.library.setOpen(true);
    _followEdits();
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
    // Printed for the screen, unless the session keeps a medium, which the edit then has.
    final kept = sessionMedium != null;
    return {
      ...edit,
      'medium': kept ? edit['medium'] : 'screen',
      'mediumFollowsFilm': kept && edit['mediumFollowsFilm'] == true,
      'negative': {
        ...negative,
        if (measured && alone && negative['scanLight'] != 'rgb' && measuredCamera(scan))
          'crosstalk': 0.25,
        if (measured) 'balanceStrength': negative['balanceStrength'] ?? defaultBalanceStrength,
      },
    };
  }

  // ── The roll's film, and a frame's edit ──────────────────────────────────────────────────

  /// The film the session's frames are read as; null for Automatic: the film the roll is on
  /// already, else the first one its clear film looks like.
  String? get film => _film;
  String? _film;

  /// The films a negative can be read as, in the catalogue's order.
  List<Json> get films => [
        for (final stock in editor.stocks)
          if (readsNegative(stock)) stock,
      ];

  /// Reads the session's frames as `id`: those captured, which are developed again, and those
  /// to come. Null is Automatic, which leaves the frames captured as they are.
  void setFilm(String? id) {
    if (id != null && !films.any((film) => film['id'] == id)) return;
    if (_film == id) return;
    _film = id;
    if (id != null) {
      for (final frame in captures) {
        final edit = frame.edit;
        if (edit != null && edit['stock'] != id) {
          final next = _onFilm(edit, id);
          _setEdit(frame, _onMedium(next) ?? next);
        }
      }
    }
    notifyListeners();
  }

  Json _onFilm(Json edit, String id) => copyEdit(edit)
    ..['stock'] = id
    ..['medium'] = mediumOnFilm(edit, editor.stockById(id));

  // ── Output medium ────────────────────────────────────────────────────────────────────────
  //
  // What the session's frames are printed on, kept from one session to the next: a paper, a
  // print film, the screen, or each frame's own film (Match Film). The frames captured are
  // printed on it again and those to come start on it; a frame can still be printed on another
  // from its own bar, until the session's medium is chosen again.

  static const _mediumKey = 'scan.medium';

  /// The session's medium when it is each frame's own film's.
  static const matchFilm = 'film';

  /// The medium kept for the session: a medium's id, [matchFilm], or null while none was
  /// chosen, when a frame is printed as it starts (for the screen).
  String? get sessionMedium => editor.settings.get<String>(_mediumKey);

  /// The film whose media the session offers: the one chosen, else the newest frame's.
  Json? get _sessionStock {
    final id = _film ?? captures.reversed.map((frame) => frame.film).nonNulls.firstOrNull;
    return id == null ? null : editor.stocks.where((stock) => stock['id'] == id).firstOrNull;
  }

  static List<({String id, String name})> _mediaOf(Json? stock) {
    final media = (stock?['media'] as List?) ?? const [];
    if (media.isEmpty) return const [(id: 'screen', name: 'Digital Reference')];
    return [
      for (final medium in media.cast<Map>())
        (id: medium['id'] as String, name: medium['name'] as String),
    ];
  }

  static bool _matchesFilm(Json? stock) =>
      stock?['filmMedium'] != null && stock?['reflectionPrint'] != true;

  /// The media the session can keep, as the editor's Output Medium lists them for its film.
  List<({String id, String name})> get sessionMedia => _mediaOf(_sessionStock);

  /// Whether the session's film has a medium of its own to follow (Match Film).
  bool get sessionCanMatchFilm => _matchesFilm(_sessionStock);

  /// Keeps `choice` as the session's medium (a medium's id or [matchFilm]): the frames
  /// captured are printed on it again, and those to come start on it.
  void setSessionMedium(String choice) {
    final offered = choice == matchFilm
        ? sessionCanMatchFilm
        : sessionMedia.any((medium) => medium.id == choice);
    if (!offered) return;
    editor.settings.set(_mediumKey, choice);
    for (final frame in captures) {
      final edit = frame.edit;
      final next = edit == null ? null : _onMedium(edit);
      if (next != null) _setEdit(frame, next);
    }
    notifyListeners();
  }

  /// `edit` printed on the session's medium; null where it is already, where none is kept, or
  /// where the edit's film does not offer it, when the frame keeps its own.
  Json? _onMedium(Json edit) {
    final choice = sessionMedium;
    if (choice == null) return null;
    final stock = editor.stocks.where((stock) => stock['id'] == edit['stock']).firstOrNull;
    final String medium;
    final bool follows;
    if (choice == matchFilm) {
      if (!_matchesFilm(stock)) return null;
      medium = stock!['filmMedium'] as String;
      follows = true;
    } else {
      if (!_mediaOf(stock).any((entry) => entry.id == choice)) return null;
      medium = choice;
      follows = false;
    }
    if (edit['medium'] == medium && (edit['mediumFollowsFilm'] == true) == follows) return null;
    return copyEdit(edit)
      ..['medium'] = medium
      ..['mediumFollowsFilm'] = follows;
  }

  // ── Scan Setup ───────────────────────────────────────────────────────────────────────────

  static const _lightKey = 'scan.light', _scannedWithKey = 'scan.scannedWith';

  /// The lights a roll can be scanned under, as an edit names them (`negative.scanLight`).
  static const scanLights = ['white', 'screen', 'halogen', 'rgb'];

  /// The light behind the film, which changes how much of each dye every channel sees.
  String get scanLight {
    final kept = editor.settings.get<String>(_lightKey);
    return scanLights.contains(kept) ? kept! : scanLights.first;
  }

  /// What takes the scan (`negative.camera`): null reads the camera's file through that
  /// camera's own measured colour where it is one of those measured, 'generic' as any camera's.
  String? get scannedWith =>
      editor.settings.get<String>(_scannedWithKey) == 'generic' ? 'generic' : null;

  /// Says what light is behind the film: the frames captured are developed again under it, the
  /// frames to come are read under it, and the live view's film is read again.
  void setScanLight(String light) {
    if (!scanLights.contains(light) || light == scanLight) return;
    editor.settings.set(_lightKey, light);
    _setupChanged();
  }

  /// Says what takes the scan: null for the camera's own measured colour, 'generic' for any
  /// camera's.
  void setScannedWith(String? camera) {
    final next = camera == 'generic' ? 'generic' : null;
    if (next == scannedWith) return;
    editor.settings.set(_scannedWithKey, next ?? 'auto');
    _setupChanged();
  }

  void _setupChanged({bool areaCleared = false}) {
    for (final frame in captures) {
      final edit = frame.edit;
      final next = edit == null ? null : _onSetup(edit, areaCleared: areaCleared);
      if (next != null) _setEdit(frame, next);
    }
    // The live view's film is another colour under another light, and is measured again.
    _liveFilm = null;
    notifyListeners();
  }

  /// `edit` with the session's Scan Setup and picture area; null where it has them already, or
  /// is not a negative read through its scan's light and camera. A frame keeps a picture area
  /// of its own while the session has none, unless the session's was just cleared.
  Json? _onSetup(Json edit, {bool areaCleared = false}) {
    final negative = edit['negative'] as Json?;
    if (negative == null || !readsModel(negative)) return null;
    final light = scanLight, camera = scannedWith;
    final picked = area;
    final wanted = picked != null
        ? cropJson(_areaOn(edit, picked))
        : areaCleared
        ? null
        : negative['area'];
    if ((negative['scanLight'] ?? scanLights.first) == light &&
        negative['camera'] == camera &&
        jsonEncode(negative['area']) == jsonEncode(wanted)) {
      return null;
    }
    return copyEdit(edit)
      ..['negative'] = {
        for (final entry in negative.entries)
          if (entry.key != 'camera' && entry.key != 'area') entry.key: entry.value,
        'scanLight': light,
        'camera': ?camera,
        'area': ?wanted,
      };
  }

  // ── Picture area ─────────────────────────────────────────────────────────────────────────
  //
  // Where the picture is in what the camera sees, picked once on the live view: four corners,
  // which the holder and the camera keep for every frame of the session. The frames are
  // measured inside it (`negative.area`, the editor's Picture Area), so a holder, bare light
  // beside the film or the rebate does not set how a frame is printed; so is the live view.

  static const _areaKey = 'scan.area';

  /// The picture area picked on the live view: four corners as unit points of the camera's
  /// picture, top left first; null where the frames are measured over their middle.
  List<ui.Offset>? get area {
    final kept = editor.settings.get<String>(_areaKey);
    if (kept == null || kept.isEmpty) return null;
    try {
      final corners = jsonDecode(kept);
      if (corners is! List || corners.length != 4) return null;
      final points = cropPoints(corners);
      return validCrop(points) ? points : null;
    } catch (_) {
      return null;
    }
  }

  /// The corners the live view shows to be moved: the area picked, else where picking starts,
  /// the picture less a tenth at each edge, which is what a frame without an area measures.
  List<ui.Offset> get areaPoints => area ?? rectangleCrop(.1, .1, .9, .9);

  /// Whether the picture area is being picked on the live view.
  bool selectingArea = false;

  /// Select Picture Area, and Done: leaving keeps the corners as they stand.
  void toggleArea() {
    if (!open) return;
    if (selectingArea) {
      // Shown and left as they were, the corners are the area.
      if (area == null) setArea(areaPoints);
      _set(() => selectingArea = false);
      return;
    }
    // The area is picked on the whole picture of the live view.
    if (shown != null) show(null);
    if (magnification != 0) unawaited(magnify(0));
    _set(() => selectingArea = true);
  }

  /// The corners the live view's overlay was let go at: the frames captured are developed
  /// again measured inside them, the frames to come are, and the live view is read again.
  void setArea(List<ui.Offset> corners) {
    if (!validCrop(corners)) return;
    final next = jsonEncode(cropJson(corners));
    if (next == editor.settings.get<String>(_areaKey)) return;
    editor.settings.set(_areaKey, next);
    _setupChanged();
  }

  /// Clear Picture Area: the frames measure their middle again.
  void clearArea() {
    if (area == null && !selectingArea) return;
    selectingArea = false;
    if (editor.settings.get<String>(_areaKey) == null) return notifyListeners();
    editor.settings.set(_areaKey, null);
    _setupChanged(areaCleared: true);
  }

  /// The session's picture area on a frame as `edit` has it turned and flipped: an area is of
  /// the oriented frame, which is turned before it is flipped.
  static List<ui.Offset> _areaOn(Json edit, List<ui.Offset> area) {
    var corners = area;
    final turns = ((edit['rotation'] as num?) ?? 0).toInt() % 4;
    for (var turn = 0; turn < turns; turn++) {
      corners = rotatedCrop(corners);
    }
    return edit['flip'] == true ? flippedCrop(corners) : corners;
  }

  /// Turns or flips a captured frame as it shows: at once on the positive it has, and in its
  /// edit, which the editor opens it with.
  void move(ScanCapture frame, FrameMove move) {
    final edit = frame.edit;
    if (!open || edit == null || !captures.contains(frame)) return;
    if (frame.positive != null) frame._moved(move);
    _setEdit(frame, movedEdit(edit, move));
    notifyListeners();
  }

  /// The frame the strip shows large, with what can be done to it: the one the pointer is on.
  ScanCapture? previewed;

  void preview(ScanCapture? frame) {
    // The frame shown in the live view's place is large already.
    if (frame != null && (!captures.contains(frame) || identical(frame, shown))) frame = null;
    if (identical(previewed, frame)) return;
    _set(() => previewed = frame);
  }

  /// The frame shown in the live view's place, to look at with what can be done to it at once;
  /// null while the live view shows. The camera stays as it is, and its live view goes on
  /// behind the frame: the sharpness meter and the focus steps work as before.
  ScanCapture? shown;

  /// Shows a frame of the strip in the live view's place; with null, the live view again.
  void show(ScanCapture? frame) {
    if (frame != null && !captures.contains(frame)) frame = null;
    if (identical(shown, frame)) return;
    // The picture area is picked on the live view.
    if (frame != null && selectingArea) toggleArea();
    _set(() {
      shown = frame;
      if (frame != null && identical(previewed, frame)) previewed = null;
    });
    _lookChanged();
  }

  // ── Looking at a frame ────────────────────────────────────────────────────────────────────
  //
  // The frame shown is opened in the editor behind the session, and the session shows the
  // editor's own canvas of it: magnified to the scan's pixels, cropped with the crop tool, on
  // the output medium chosen for it, as the editor would show it. The editor's viewer rests
  // meanwhile (`looking`). A frame the session opened for this is closed again when another
  // is shown or the live view comes back; its edit is kept as the editor keeps any.

  /// Whether a frame is shown in the live view's place.
  bool get looking => open && !editing && shown != null;

  /// The frame shown as the editor has it open, once it has: what the session's canvas shows.
  /// Until then the frame's positive stands in for it.
  PhotoDocument? get lookedAt {
    final frame = shown, doc = editor.active;
    return looking && frame != null && doc != null && doc.path == frame.path ? doc : null;
  }

  /// How long a frame is shown before it is opened: frames gone through with the arrow keys
  /// are not each opened.
  static const lookAfter = Duration(milliseconds: 200);

  Timer? _lookSoon;
  Future<void> _lookWork = Future.value();

  /// The document the session opened to show a frame, which it closes again.
  String? _lookOpened;

  /// The frame shown changed: the crop tool and the magnification were the last frame's, and
  /// the editor is brought to the frame showing now.
  void _lookChanged() {
    _lookSoon?.cancel();
    if (editor.crop.showing) editor.crop.done();
    if (editor.zoomed) editor.setZoom(null);
    if (shown == null) {
      _bringSoon();
    } else {
      _lookSoon = Timer(lookAfter, _bringSoon);
    }
  }

  /// One after another: an opening is not overtaken by the closing of what it opens.
  void _bringSoon() {
    _lookWork = _lookWork.then((_) => _bring()).catchError((Object e) {
      editor.showError('The frame could not be opened: $e');
    });
  }

  /// Brings the editor to the frame the session shows now: the frame it opened for the one
  /// before is closed, and this one opened.
  Future<void> _bring() async {
    if (editing) return;
    final frame = open ? shown : null;
    final path = frame?.path;
    final opened = _lookOpened;
    if (opened != null && opened != path) {
      _lookOpened = null;
      final at = editor.documents.indexWhere((doc) => doc.path == opened);
      if (at >= 0) await editor.closeDocument(at);
      if (open && !editing) _followEdits();
    }
    if (frame == null || path == null || !captures.contains(frame)) return;
    if (!editor.documents.any((doc) => doc.path == path)) _lookOpened = path;
    await editor.strip.openRoll([
      for (final capture in captures) PhotoFile(capture.name, path: capture.path, negative: true),
    ], shown: path);
    if (open && !editing) _followEdits();
    notifyListeners();
  }

  /// An edit made on the session's canvas, or by the editor, shows in the strip soon after.
  Timer? _editedSoon;
  void _edited(EditChange change) {
    if (!open || editing || !captures.any((capture) => capture.path == change.doc.path)) return;
    _editedSoon?.cancel();
    _editedSoon = Timer(const Duration(milliseconds: 300), () {
      if (open && !editing) _followEdits();
    });
  }

  /// The film of the frame shown, once it is open.
  Json? get _lookedStock {
    final id = lookedAt?.edit['stock'];
    return id == null ? null : editor.stocks.where((stock) => stock['id'] == id).firstOrNull;
  }

  /// The output media the frame shown can be printed on, as the editor's Output Medium lists
  /// them; empty until the frame is open.
  List<({String id, String name})> get media {
    if (lookedAt == null) return const [];
    final media = (_lookedStock?['media'] as List?) ?? const [];
    if (media.isEmpty) return const [(id: 'screen', name: 'Digital Reference')];
    return [
      for (final medium in media.cast<Map>())
        (id: medium['id'] as String, name: medium['name'] as String),
    ];
  }

  /// The medium the frame shown is printed on.
  String? get medium {
    final doc = lookedAt;
    if (doc == null) return null;
    return (doc.edit['medium'] ?? _lookedStock?['defaultMedium'] ?? 'screen') as String;
  }

  /// Whether the frame's film has a medium of its own to follow (Match Film), and whether the
  /// frame follows it.
  bool get canMatchFilm {
    final stock = _lookedStock;
    return stock?['filmMedium'] != null && stock?['reflectionPrint'] != true;
  }

  bool get mediumMatchesFilm => canMatchFilm && lookedAt?.edit['mediumFollowsFilm'] == true;

  /// Prints the frame shown on another output medium; with null, on its film's own.
  void setMedium(String? id) {
    if (lookedAt == null) return;
    if (id == null) {
      if (!canMatchFilm || mediumMatchesFilm) return;
      editor.change({'medium': _lookedStock!['filmMedium'], 'mediumFollowsFilm': true});
    } else if (media.any((entry) => entry.id == id) && (id != medium || mediumMatchesFilm)) {
      editor.change({'medium': id, 'mediumFollowsFilm': false});
    }
  }

  /// Opens the crop tool on the frame shown, or closes it with the crop made.
  void toggleCrop() {
    if (lookedAt == null) return;
    editor.crop.showing ? editor.crop.done() : editor.setPanel(Panel.crop);
  }

  /// Shows the frame `by` places along the strip from the one shown, where there is one.
  void showBeside(int by) {
    final from = shown;
    final at = from == null ? -1 : captures.indexOf(from);
    if (at < 0) return;
    final next = at + by;
    if (next >= 0 && next < captures.length) show(captures[next]);
  }

  /// A frame's edit as the editor has it: an open frame's own, one waiting in the editor's
  /// strip, the one kept for it, else a new frame's on its roll.
  Json _editOf(ScanCapture frame) {
    final open = editor.documents.where((doc) => doc.path == frame.path).firstOrNull;
    if (open != null) return open.edit;
    final waiting = editor.strip.frames.peek(frame.path);
    if (waiting != null) return waiting.edit;
    final start = editor.keptEdits
        .startingEdit(frame.identity, editor.edit['stock'] as String?, quiet: true);
    return editor.negatives.openingEdit(frame.path, start, frame.scan, look: true);
  }

  /// Gives a frame an edit, where the editor has the frame: in an open frame's history as a
  /// step Undo takes back, on one waiting in its strip, else kept for when it opens. Its
  /// positive is developed again.
  void _setEdit(ScanCapture frame, Json edit) {
    final open = editor.documents.where((doc) => doc.path == frame.path).firstOrNull;
    final waiting = editor.strip.frames.peek(frame.path);
    if (open != null && open == editor.active) {
      editor.change(edit);
    } else if (open != null) {
      final history = open.history;
      history.past.add(history.present);
      history.future.clear();
      history.present = edit;
      history.group = null;
      editor.keptEdits.keep(open);
    } else if (waiting != null) {
      editor.strip.frames.setEdit(waiting, edit);
    } else {
      // Kept as the roll's lead, so the frames read after it start on its film.
      editor.negatives.leadUnopened(frame.path, frame.identity, edit);
    }
    _changed(frame, edit);
  }

  /// A frame's edit is `edit` from here on: its positive is developed again.
  void _changed(ScanCapture frame, Json edit) {
    frame.edit = edit;
    frame._version++;
    frame.refreshing = true;
    unawaited(_develop(frame, _strip));
  }

  /// The file at `path` is another picture now (a retake): what the editor read of the one
  /// before is forgotten, and a frame open on it is closed.
  void _replaced(String path) {
    editor.strip.frames.forget(path);
    final at = editor.documents.indexWhere((doc) => doc.path == path);
    if (at >= 0) unawaited(editor.closeDocument(at));
  }

  /// Frames edited in the editor show in the session as they were left.
  void _followEdits() {
    for (final frame in captures) {
      final before = frame.edit;
      if (before == null) continue;
      final now = _editOf(frame);
      if (sameEdit(before, now)) continue;
      _changed(frame, now);
    }
  }

  /// Develops a captured frame's positive, and again while its edit changes under the develop:
  /// the positive that stays is the one of the edit the frame has.
  Future<void> _develop(ScanCapture frame, int run) async {
    if (frame._inDevelop) return;
    frame._inDevelop = true;
    try {
      while (run == _strip && captures.contains(frame)) {
        final version = frame._version;
        final (image, why) = await _positive(frame, run);
        if (run != _strip || !captures.contains(frame)) {
          image?.dispose();
          return;
        }
        if (version != frame._version) {
          image?.dispose();
          continue;
        }
        if (image != null) {
          // The picture showing is drawn once more before the new one takes its place.
          final old = frame.positive;
          scheduleMicrotask(() => old?.dispose());
          frame
            ..positive = image
            ..turns = 0
            ..mirrored = false;
        }
        frame
          ..problem = image == null ? why : null
          ..developing = false
          ..refreshing = false;
        notifyListeners();
        return;
      }
    } finally {
      frame._inDevelop = false;
    }
  }

  /// A frame's positive as its edit stands: the engine reads the file small as a negative, and
  /// prints it as the editor opens the frame, without grain or halation. The first time, the
  /// frame takes the edit a new frame of its roll opens with, on the session's film.
  Future<(ui.Image?, String?)> _positive(ScanCapture frame, int run) async {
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
      if (run != _strip) return (null, null);
      final scan = read.json['negative'] as Json?;
      if (frame.edit == null) {
        frame
          ..identity = read.json['identity'] as String?
          ..scan = scan;
        var first = _editOf(frame);
        var leads = false;
        final film = _film;
        if (film != null && first['stock'] != film && films.any((f) => f['id'] == film)) {
          first = _onFilm(first, film);
          leads = true;
        }
        // A frame this session captured was scanned as the session's Scan Setup says; one the
        // folder had already keeps what it was read with, until the setup is changed.
        final setup = frame.earlier ? null : _onSetup(first);
        if (setup != null) {
          first = setup;
          leads = true;
        }
        // And printed on the medium the session keeps.
        final printed = frame.earlier ? null : _onMedium(first);
        if (printed != null) {
          first = printed;
          leads = true;
        }
        if (leads) editor.negatives.leadUnopened(frame.path, frame.identity, first);
        frame.edit = first;
      }
      final edit = _onVogel(frame.edit!, scan);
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
      for (var attempt = 0; attempt < 6 && image == null && run == _strip; attempt++) {
        try {
          final bytes = (await engine.call('render', request)).bytes('preview');
          if (bytes == null) throw FotufilmException('The engine developed no picture.');
          image = await decodePositive(bytes);
        } on FotufilmCancelled {
          await Future<void>.delayed(const Duration(milliseconds: 120));
        }
      }
      if (image == null && run == _strip) why = 'The positive could not be developed just now.';
    } catch (e) {
      why = '$e';
    } finally {
      if (handle != null) {
        unawaited(
            engine.call('release', {'handle': handle}).catchError((_) => EngineReply(null, null)));
      }
    }
    return (image, why);
  }

  @override
  void dispose() {
    _run++;
    _strip++;
    _search?.cancel();
    for (final capture in captures) {
      capture.positive?.dispose();
    }
    frame.value?.image.dispose();
    frame.dispose();
    super.dispose();
  }
}
