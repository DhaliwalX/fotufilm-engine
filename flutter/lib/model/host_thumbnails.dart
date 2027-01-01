// Small pictures of files that are not open, drawn by the engine's `thumbnail` call from the file
// in place (Sources/FotufilmHost/HostService+Thumbnails.swift): a still's embedded or reduced
// preview, a movie's first frame or the one about a time. The library's prints, the strip's waiting
// photos and a movie's timeline show them.
// A few are drawn at once beside the editor's develops (`callAside`), the newest request first,
// and only while someone still wants them. They arrive as pixels, so nothing is encoded or
// decoded twice.
import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import '../engine/engine.dart';
import 'library_model.dart' show libraryMediaKind;

class HostThumbnails {
  HostThumbnails(this._engine);

  final EngineConnection? Function() _engine;

  /// How many bytes of pictures are kept for prints that scrolled away, the least recently shown
  /// dropped first: some 170 at the library's middle size, thousands at its smallest.
  static const retained = 160 << 20;
  final _cache = <String, ui.Image>{};
  int _bytes = 0;

  static int _bytesOf(ui.Image image) => image.width * image.height * 4;

  void _drop(String key) {
    final image = _cache.remove(key);
    if (image != null) _bytes -= _bytesOf(image);
  }
  final Set<String> _none = {};

  /// Those drawn without the file, which a cloud disk had not downloaded.
  final Set<String> _away = {};

  /// The jobs waiting, the last asked for at the end, those that take a moment apart from the rest.
  /// One asked for again is put there once more, and its earlier place, whose turn has gone by, is
  /// passed over.
  final List<(_Job, int)> _quick = [], _slow = [];
  final Map<String, _Job> _waiting = {};

  /// The jobs being drawn now.
  final Map<String, _Job> _drawing = {};

  /// Thumbnails drawn at once: enough to keep every thumbnail isolate busy, with some always left
  /// for the quick ones, so that a scan or a movie holds none of them up.
  static const parallel = 6, _slowAtOnce = 4;
  int _running = 0, _slowRunning = 0;

  /// The longest edge of the small picture a camera leaves in a RAW or a JPEG, which is read in a
  /// moment.
  static const smallEdge = 160;

  /// Whether `path` has one.
  static bool hasSmall(String path) {
    final kind = libraryMediaKind(path);
    return kind == 'raw' || (kind != null && RegExp(r'\.jpe?g$', caseSensitive: false).hasMatch(path));
  }

  /// What a file's picture is kept under: its path, size and date, so a replaced file is drawn
  /// again.
  static String keyOf(String path, int maxEdge, [Object? stamp]) => '$path|$maxEdge|$stamp';

  /// The picture drawn already, if any.
  ui.Image? peek(String path, int maxEdge, [Object? stamp]) {
    final key = keyOf(path, maxEdge, stamp);
    final image = _cache.remove(key);
    if (image != null) _cache[key] = image;
    return image;
  }

  /// Whether the engine could not draw this file.
  bool failed(String path, int maxEdge, [Object? stamp]) =>
      _none.contains(keyOf(path, maxEdge, stamp));

  /// The file's picture, or null when the engine draws none. `wanted` is asked before drawing,
  /// so a tile that scrolled away costs nothing. A movie's is of the frame about `time`, when
  /// given, which the caller's `stamp` is to tell apart.
  Future<ui.Image?> request(String path,
      {required int maxEdge, Object? stamp, double? time, bool Function()? wanted}) {
    final key = keyOf(path, maxEdge, stamp);
    final cached = peek(path, maxEdge, stamp);
    if (cached != null) return Future.value(cached);
    if (_none.contains(key)) return Future.value(null);
    final job = _waiting[key];
    if (job != null) {
      job.wanted.add(wanted ?? () => true);
      // Asked again: it is on screen now, so it goes first.
      _enqueue(job);
      return job.done.future;
    }
    if (_drawing[key] case final job?) return job.done.future;
    final next = _waiting[key] = _Job(key, path, maxEdge, time, wanted ?? () => true);
    _enqueue(next);
    _pumpSoon();
    return next.done.future;
  }

  /// A picture asked for before is on screen now, so it goes first.
  void hurry(String path, int maxEdge, [Object? stamp]) {
    final job = _waiting[keyOf(path, maxEdge, stamp)];
    if (job != null) _enqueue(job);
  }

  /// Forgets a file's pictures (renamed or trashed).
  void forget(String path) {
    final prefix = '$path|';
    [for (final key in _cache.keys) if (key.startsWith(prefix)) key].forEach(_drop);
    _none.removeWhere((key) => key.startsWith(prefix));
    _away.removeWhere((key) => key.startsWith(prefix));
  }

  /// The file was read, so it is here: what stood in for it is drawn again from it.
  void arrived(String path) {
    final prefix = '$path|';
    if (_away.any((key) => key.startsWith(prefix)) || _none.any((key) => key.startsWith(prefix))) {
      forget(path);
    }
  }

  void _enqueue(_Job job) {
    final queue = job.quick ? _quick : _slow;
    queue.add((job, ++job.turn));
    if (queue.length > 256 && queue.length > _waiting.length * 4) {
      queue.removeWhere((entry) => entry.$2 != entry.$1.turn);
    }
  }

  bool _pumping = false;

  /// Starts what there is room for, once everything asked for together is waiting.
  void _pumpSoon() {
    if (_pumping) return;
    _pumping = true;
    scheduleMicrotask(() {
      _pumping = false;
      _pump();
    });
  }

  void _pump() {
    while (_running < parallel) {
      final queue = _quick.isNotEmpty ? _quick : _slow;
      if (queue.isEmpty || (identical(queue, _slow) && _slowRunning >= _slowAtOnce)) return;
      final (job, turn) = queue.removeLast();
      if (turn != job.turn) continue;
      _waiting.remove(job.key);
      if (!job.wanted.any((wanted) => wanted())) {
        job.done.complete(null);
        continue;
      }
      _running++;
      if (!job.quick) _slowRunning++;
      _drawing[job.key] = job;
      _draw(job).then((image) {
        _drawing.remove(job.key);
        if (image == null) {
          _none.add(job.key);
        } else {
          _drop(job.key);
          _cache[job.key] = image;
          _bytes += _bytesOf(image);
          while (_bytes > retained && _cache.length > 1) {
            _drop(_cache.keys.first);
          }
        }
        job.done.complete(image);
      }).whenComplete(() {
        _running--;
        if (!job.quick) _slowRunning--;
        _pump();
      });
    }
  }

  Future<ui.Image?> _draw(_Job job) async {
    try {
      final engine = _engine();
      if (engine == null) return null;
      final answer = await engine
          .callAside('thumbnail', {
        'path': job.path,
        'maxEdge': job.maxEdge,
        'pixels': true,
        'time': ?job.time,
      });
      final pixels = answer.bytes('thumbnail');
      final width = (answer.json['width'] as num?)?.toInt() ?? 0;
      final height = (answer.json['height'] as num?)?.toInt() ?? 0;
      if (pixels == null || width <= 0 || height <= 0) return null;
      if (answer.json['away'] == true) _away.add(job.key);
      return await _image(pixels, width, height);
    } catch (_) {
      return null;
    }
  }

  static Future<ui.Image> _image(Uint8List rgba, int width, int height) async {
    final buffer = await ui.ImmutableBuffer.fromUint8List(rgba);
    final descriptor = ui.ImageDescriptor.raw(buffer,
        width: width, height: height, pixelFormat: ui.PixelFormat.rgba8888);
    final codec = await descriptor.instantiateCodec();
    final frame = await codec.getNextFrame();
    codec.dispose();
    descriptor.dispose();
    buffer.dispose();
    return frame.image;
  }
}

class _Job {
  _Job(this.key, this.path, this.maxEdge, this.time, bool Function() wanted) : wanted = [wanted];
  final String key, path;
  final int maxEdge;
  final double? time;
  final List<bool Function()> wanted;
  int turn = 0;
  late final bool quick = maxEdge <= HostThumbnails.smallEdge && HostThumbnails.hasSmall(path);
  final done = Completer<ui.Image?>();
}
