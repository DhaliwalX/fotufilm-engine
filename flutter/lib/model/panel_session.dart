// Another app's panel on a photograph: the Lightroom Classic plug-in's
// (lightroom/Fotufilm.lrplugin/Panel.lua), which shows Fotufilm's controls inside Lightroom, as
// the DaVinci Resolve plug-in's controls are in Resolve's inspector. The plug-in starts a copy
// of this app hidden (`--panel=<request>`, the runner keeps its editor window out of sight)
// with a request of round_trip.dart's kind, and the two talk through the request's folder.
//
// The photograph is shown by this app, in a small floating window beside the panel
// (HostWindow.panelPicture), when the request asks for that (`"picture": "window"`) and this
// app can; the answer then says `"picture": "window"`. Lightroom Classic keeps every picture a
// plug-in's dialog has shown until it quits, so its panel shows the `preview` file itself only
// when this app cannot show the photograph.
//
//   command-<n>.json   the plug-in's, numbered from 1 and taken in order:
//                        {"set": {"<id>": value, …}}   changes controls (panel_controls.dart)
//                        {"reset": true}               the film's starting edit
//                        {"apply": true}               exports every photograph of the request
//                        {"close": true}               ends the session
//   alive              rewritten by the plug-in while its panel is open: left alone for half a
//                      minute, the session ends, so a Lightroom that has gone leaves no app behind
//   state.json         this app's answer once the photograph is open and after each command:
//                        {"revision", "seq", "status", "error", "preview", "picture", "photo",
//                         "controls", "saved"}
//                      `seq` is the last command taken, `preview` the picture to show, `controls`
//                      the photograph's controls as they stand, `saved` the results written.
//                      `status` is "ready", an export's progress, or "done" once Apply has
//                      written what it could. It is written under another name and moved into
//                      place, so the plug-in never reads half of one.
//   preview-<n>.jpg    the shown photograph developed with its edit, `previewEdge` on its long
//                      edge (`windowEdge` when this app shows it); each replaces the one before.
//
// The panel shows the request's first photograph. Apply exports each of the request's
// photographs with that edit, keeping each one's own crop and straightening, to the result the
// request names (`RoundTrips.save`): a full-size 16-bit TIFF beside the original. The edit is
// kept with the photograph as any edit is, so the panel opens on it next time.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../app/host_window.dart';
import '../engine/engine.dart' show FotufilmCancelled;
import 'edit.dart';
import 'edit_settings.dart';
import 'editor.dart';
import 'negative_document.dart';
import 'panel_controls.dart';
import 'saved_edits.dart' show EditProblem;

class PanelSession {
  PanelSession(this.editor, this.requestPath,
      {this.patience = defaultPatience, Future<bool> Function(String, String, String)? showPicture})
      : folder = File(requestPath).parent.path,
        showPicture =
            showPicture ?? (HostWindow.showsPanelPicture ? HostWindow.panelPicture : null);

  final EditorModel editor;
  final String requestPath, folder;
  final Duration patience;
  late final controls = PanelControls(editor);

  /// Shows a developed photograph (its file, its name, the sender) in this app's own window
  /// beside the panel, answering whether it is shown; null where the app has no such window.
  final Future<bool> Function(String path, String title, String sender)? showPicture;

  /// The long edge of the picture the panel shows.
  static const previewEdge = 720;

  /// The long edge of the picture this app shows in its own window, which can be made larger.
  static const windowEdge = 1440;

  /// How long the plug-in may go without a sign of life.
  static const defaultPatience = Duration(seconds: 30);

  /// The fields of an edit that belong to one photograph's framing, which Apply leaves each
  /// photograph its own.
  static const _framing = [
    'rotation', 'flip', 'straighten', 'perspectiveV', 'perspectiveH', 'cropShape', 'crop', //
    'ratio', 'selective', 'portrait',
  ];

  /// Allowed capture metadata policies for streaming export commands.
  static const _metadataPolicies = {'preserve', 'preserveWithoutLocation', 'strip'};

  RoundTripRequest? _request;
  final _started = DateTime.now();
  int _seq = 0, _revision = 0, _previews = 0;
  String _status = 'ready';
  String? _error, _preview;
  String? _lookName, _lookStock, _lastSaved;
  CopiedSettings? _lookSettings;
  final List<String> _saved = [], _spent = [];
  bool _closing = false;

  /// Whether this app shows the photograph in its own window; false once it could not.
  bool _window = false;

  /// Runs the session to its end, then quits the app: this copy of it exists for the panel.
  Future<Never> run() async {
    // Nothing is on show here, so nothing develops for the screen.
    editor.renderer?.off = true;
    // Safety watchdog so a hidden Dock-less process never lingers if Lightroom disappears while an
    // engine call (such as importPath) is blocked.
    DateTime? abandonedAt;
    final watchdog = Timer.periodic(const Duration(seconds: 2), (_) async {
      try {
        if (await _abandoned()) {
          _closing = true;
          editor.engine?.cancelBackground();
          abandonedAt ??= DateTime.now();
          if (DateTime.now().difference(abandonedAt!) > const Duration(seconds: 5)) {
            exit(0);
          }
        }
      } catch (_) {}
    });
    try {
      try {
        await serve();
      } catch (e) {
        _error = '$e';
        await _answer().catchError((_) {});
      }
      try {
        if (!editor.keptEdits.paused) editor.keptEdits.flush();
        await editor.settings.flush();
      } catch (_) {}
    } finally {
      watchdog.cancel();
      exit(0);
    }
  }

  /// Opens the request's first photograph (or loads its look file for streaming exports), answers,
  /// and takes the plug-in's commands until it closes the session or goes quiet.
  Future<void> serve() async {
    // Headless sessions never mutate learned film tastes or change the film behind the panel.
    editor.filmSuggestion.paused = true;
    try {
      _request = RoundTripRequest.parse(await File(requestPath).readAsString());
    } on RoundTripProblem catch (problem) {
      _error = problem.message;
    } on FileSystemException {
      _error = 'The request cannot be read.';
    }
    final request = _request;
    if (request == null) {
      await _answer();
      return;
    }
    if (request.mode == 'export') {
      editor.keptEdits.paused = true;
      await _serveExport(request);
      return;
    }
    if (request.temporarySources) editor.keptEdits.paused = true;
    _window = request.pictureWindow && showPicture != null;
    editor.roundTrips.adopt(request);
    await _open(request.photos.first);
    if (await _stopped()) {
      _closing = true;
      return;
    }
    if (editor.active == null) {
      _error = editor.error ?? '${request.photos.first.name} could not be opened.';
    } else {
      await _develop();
    }
    if (_closing) return;
    await _answer();
    if (editor.active == null) return;
    while (!_closing) {
      final command = await _next();
      if (command == null) return;
      await _take(command);
      if (!_closing) await _answer();
    }
  }

  /// Loads the request's `.fotufilmlook` file once, then develops each photograph the plug-in
  /// sends in a `develop` command without modifying the user's kept edits.
  Future<void> _serveExport(RoundTripRequest request) async {
    final look = request.look!;
    final String text;
    try {
      text = await File(look.path).readAsString();
    } on FileSystemException {
      _error = 'The look file could not be read.';
      _status = 'error';
      await _answer();
      return;
    }
    final ({List<(String, CopiedSettings)> presets, List<(String, String)> missing}) parsed;
    try {
      parsed = readLooks(text, editor.catalogue, editor.stocks);
    } on EditProblem catch (e) {
      _error = e.message;
      _status = 'error';
      await _answer();
      return;
    }
    final chosen = look.preset == null
        ? parsed.presets.first
        : parsed.presets.where((p) => p.$1 == look.preset).firstOrNull;
    if (chosen == null) {
      _error = 'The look file does not contain “${look.preset}”.';
      _status = 'error';
      await _answer();
      return;
    }
    final missingFilm = parsed.missing.where((m) => m.$1 == chosen.$1).firstOrNull;
    if (missingFilm != null) {
      _error = 'The look “${chosen.$1}” uses “${missingFilm.$2}”, which is not installed in Fotufilm.';
      _status = 'error';
      await _answer();
      return;
    }
    _lookName = chosen.$1;
    _lookSettings = chosen.$2;
    _lookStock = chosen.$2.edit['stock'] as String?;
    _status = 'ready';
    await _answer();

    while (!_closing) {
      final command = await _next();
      if (command == null) return;
      _error = null;
      if (command['close'] == true) {
        _closing = true;
        return;
      }
      if (command['develop'] case final Map item) {
        await _developOne(request, item);
      }
      if (!_closing) await _answer();
    }
  }

  /// Opens one photograph, pastes the loaded look onto a fresh edit (keeping its grain seed and
  /// scanned-negative reading), exports it atomically to `result`, and closes the document.
  Future<void> _developOne(RoundTripRequest request, Map item) async {
    final source = item['source'], result = item['result'];
    if (source is! String ||
        result is! String ||
        !source.startsWith('/') ||
        source.endsWith('/') ||
        !result.startsWith('/') ||
        result.endsWith('/') ||
        source == result) {
      _error = 'The export command has invalid paths.';
      return;
    }
    final type = item['type'] is String ? item['type'] as String : 'image/tiff';
    if (!RoundTripRequest.matchesExportType(result, type)) {
      _error = 'The output file does not match the requested format ($type).';
      return;
    }
    final rawMeta = item['metadata'];
    final metadata = rawMeta is String && _metadataPolicies.contains(rawMeta)
        ? rawMeta
        : 'preserve';
    final rawQuality = item['quality'];
    final quality = rawQuality is num ? rawQuality.round().clamp(1, 100) : null;
    final rawMaxEdge = item['maxEdge'];
    final maxEdge = rawMaxEdge is num && rawMaxEdge >= 1 ? rawMaxEdge.round() : null;
    final overwrite = item['overwrite'] == true;
    final negative = item['negative'] == true;
    final name = item['name'] is String && (item['name'] as String).isNotEmpty
        ? item['name'] as String
        : source.split('/').last;

    if (!overwrite && FileSystemEntity.typeSync(result) != FileSystemEntityType.notFound) {
      _error = '${result.split('/').last} is already there, so the photo was not saved over it.';
      return;
    }

    editor.error = null;
    await editor.openFiles([PhotoFile(name, path: source, negative: negative)]);
    final doc = editor.documents.where((d) => d.path == source).firstOrNull;
    if (doc == null) {
      _error = editor.error ?? '$name could not be opened.';
      return;
    }
    try {
      if (await _stopped()) {
        _closing = true;
        return;
      }
      // For scanned negatives, keep the scan's detected negative film and reading (matching the
      // editor/panel) without leaking Fotufilm Desktop's user starting-film preference.
      final base = negative && doc.edit['negative'] != null
          ? editor.negatives.startingEdit(editor.blankEdit(null), doc.negativeScan, null)
          : editor.blankEdit(null);
      base['seed'] = doc.edit['seed'];
      if (negative && doc.edit['negative'] != null) {
        base['negative'] = doc.edit['negative'];
      }
      final Json developed;
      try {
        developed = pastedEdit(editor.catalogue, base, _lookSettings!, editor.stocks);
      } on EditProblem catch (e) {
        _error = e.message;
        return;
      }
      // Assign directly so batch/export runs do not overwrite the user's kept edits.
      doc.history.present = developed;

      final slash = result.lastIndexOf('/');
      final outFolder = result.substring(0, slash), outName = result.substring(slash + 1);
      final dot = outName.lastIndexOf('.');
      final ext = dot >= 0 ? outName.substring(dot + 1) : 'tif';
      try {
        Directory(outFolder).createSync(recursive: true);
      } on FileSystemException catch (e) {
        _error = '$name could not be exported. ${e.message}';
        return;
      }
      final written = '$outFolder/.$outName.saving-$pid.$ext';
      editor.error = null;
      _lastSaved = null;
      if (await _stopped()) {
        _closing = true;
        return;
      }
      final saved = await _watchingCancel(() => editor.exporter.exportTo(
            doc,
            written,
            type: type,
            quality: quality,
            metadata: metadata,
            colorSpace: editor.exporter.colorSpaceFor(type),
            maxEdge: maxEdge,
            title: 'Export to ${request.sender}',
            to: request.sender,
            finish: () async {
              if (await _stopped()) {
                _closing = true;
                throw const FotufilmCancelled();
              }
              if (!overwrite &&
                  FileSystemEntity.typeSync(result) != FileSystemEntityType.notFound) {
                throw FileSystemException(
                    '${result.split('/').last} is already there, so the photo was not saved over it.',
                    result);
              }
              await File(written).rename(result);
              return result;
            },
            discard: () async {
              final file = File(written);
              if (await file.exists()) await file.delete();
            },
          ));
      if (saved != null) {
        _lastSaved = result;
      } else if (!_closing) {
        _error = editor.error ?? '$name was not exported.';
      }
    } finally {
      final index = editor.documents.indexOf(doc);
      if (index >= 0) await editor.closeDocument(index);
    }
  }

  /// Runs an async export while watching for a `cancel` marker, a queued `close` command, or
  /// abandonment, cancelling the background engine immediately so no orphan file is placed.
  Future<T> _watchingCancel<T>(Future<T> Function() work) async {
    var active = true;
    final timer = Timer.periodic(const Duration(milliseconds: 150), (_) async {
      if (!active) return;
      if (await _stopped()) {
        _closing = true;
        editor.engine?.cancelBackground();
      }
    });
    try {
      return await work();
    } finally {
      active = false;
      timer.cancel();
    }
  }

  /// Whether the plug-in asked to stop immediately (`cancel` file, queued `close` command, or
  /// abandonment).
  Future<bool> _stopped() async {
    if (_closing) return true;
    if (await File('$folder/cancel').exists()) return true;
    final nextCommand = File('$folder/command-${_seq + 1}.json');
    if (await nextCommand.exists()) {
      try {
        final decoded = jsonDecode(await nextCommand.readAsString());
        if (decoded is Map && decoded['close'] == true) return true;
      } catch (_) {}
    }
    return _abandoned();
  }

  Future<void> _open(RoundTripPhoto photo) => editor.openFiles(
      [PhotoFile(photo.name, path: photo.source, negative: photo.negative)]);

  /// The plug-in's next command, once it is there; null when the plug-in has gone.
  Future<Json?> _next() async {
    final file = File('$folder/command-${_seq + 1}.json');
    for (var waited = 0;; waited++) {
      if (await File('$folder/cancel').exists()) return null;
      if (await file.exists()) {
        _seq++;
        try {
          final command = jsonDecode(await file.readAsString());
          return command is Map ? command.cast<String, dynamic>() : <String, dynamic>{};
        } on FormatException {
          return <String, dynamic>{};
        }
      }
      // Looked for about once a second.
      if (waited % 25 == 24 && await _abandoned()) return null;
      await Future<void>.delayed(const Duration(milliseconds: 40));
    }
  }

  /// Whether the plug-in has given no sign of life for too long, or its folder has gone.
  Future<bool> _abandoned() async {
    if (!await Directory(folder).exists()) return true;
    final alive = File('$folder/alive');
    final last = await alive.exists() ? await alive.lastModified() : _started;
    return DateTime.now().difference(last) > patience;
  }

  Future<void> _take(Json command) async {
    _error = null;
    if (command['close'] == true) {
      _closing = true;
      return;
    }
    if (command['set'] case final Map changes) {
      for (final MapEntry(:key, :value) in changes.entries) {
        if (key is String) controls.set(key, value);
      }
      await _develop();
    }
    if (command['reset'] == true) {
      final edit = editor.edit;
      // A scanned negative stays one, read as it was.
      editor.change({
        ...editor.blankEdit(edit['stock'] as String?),
        for (final field in _framing) field: edit[field],
        'negative': edit['negative'],
      });
      await _develop();
    }
    if (command['apply'] == true) await _apply();
  }

  /// Develops the shown photograph for the panel's picture.
  Future<void> _develop() async {
    final doc = editor.active;
    if (doc == null) return;
    if (await _stopped()) {
      _closing = true;
      return;
    }
    final path = '$folder/preview-${++_previews}.jpg';
    editor.error = null;
    final saved = await _watchingCancel(() => editor.exporter.exportTo(doc, path,
        type: 'image/jpeg',
        metadata: 'strip',
        title: 'Preview',
        maxEdge: _window ? windowEdge : previewEdge));
    if (_closing) {
      final file = File(path);
      if (await file.exists()) await file.delete();
      return;
    }
    if (saved == null) {
      _error = editor.error ?? 'The picture could not be developed.';
      return;
    }
    if (_window && !await showPicture!(path, doc.name, _request?.sender ?? '')) {
      // The window could not show it: the panel shows the picture after all, at its own size.
      _window = false;
      await File(path).delete();
      return _develop();
    }
    if (_preview != null) _spent.add(_preview!);
    _preview = path;
  }

  /// Apply: every photograph of the request exported with the shown one's edit, each keeping
  /// its own framing. The answer after each says how far it is, and cancellation stops remaining
  /// photographs immediately without leaving orphan files.
  Future<void> _apply() async {
    final request = _request!, shown = editor.active;
    if (shown == null) return;
    final edit = copyEdit(editor.edit);
    final failed = <String>[];
    for (final (i, photo) in request.photos.indexed) {
      if (await _stopped()) {
        _closing = true;
        break;
      }
      _status = request.photos.length == 1
          ? 'Exporting ${photo.name}'
          : 'Exporting ${photo.name} · ${i + 1} of ${request.photos.length}';
      await _answer();
      PhotoDocument? doc = shown;
      if (i > 0) {
        await _open(photo);
        doc = editor.documents.where((d) => d.path == photo.source).firstOrNull;
        if (await _stopped()) {
          _closing = true;
          if (doc != null && doc != shown) {
            final idx = editor.documents.indexOf(doc);
            if (idx >= 0) await editor.closeDocument(idx);
          }
          break;
        }
        if (doc != null && editor.active == doc) {
          final ownNegative = doc.edit['negative'];
          final panelNegative = edit['negative'];
          editor.restore({
            ...edit,
            for (final field in _framing) field: doc.edit[field],
            'seed': doc.edit['seed'],
            if (ownNegative is Map && panelNegative is Map)
              'negative': {
                ...ownNegative.cast<String, dynamic>(),
                if (panelNegative.containsKey('scanLight')) 'scanLight': panelNegative['scanLight'],
                if (panelNegative.containsKey('balance')) 'balance': panelNegative['balance'],
              },
          });
        }
      }
      editor.error = null;
      final saved = doc == null
          ? null
          : await _watchingCancel(() => editor.roundTrips.save(doc!, photo, () async {
                if (await _stopped()) {
                  _closing = true;
                  return true;
                }
                return false;
              }));
      if (saved != null) {
        _saved.add(photo.result);
      } else if (!_closing) {
        failed.add('${photo.name} was not exported. ${editor.error ?? ''}'.trim());
      }
      if (i > 0 && doc != null && doc != shown) {
        final idx = editor.documents.indexOf(doc);
        if (idx >= 0) await editor.closeDocument(idx);
      }
      if (_closing) break;
    }
    _status = _closing ? 'canceled' : 'done';
    if (failed.isNotEmpty) _error = failed.join(' ');
    if (_closing) await _answer();
  }

  /// Writes the session's state for the plug-in, whole at every moment, and clears away the
  /// pictures it has moved on from.
  Future<void> _answer() async {
    final doc = editor.active;
    final exporting = _request?.mode == 'export';
    final state = {
      'revision': ++_revision,
      'seq': _seq,
      'pid': pid,
      'status': _status,
      'error': _error,
      'preview': _preview,
      if (_window) 'picture': 'window',
      if (_lookName != null) 'look': {'name': _lookName, 'stock': _lookStock},
      'photo': doc == null || exporting
          ? null
          : {
              'name': doc.name,
              'negative': isNegative(doc.edit),
              'count': _request?.photos.length ?? 1,
            },
      'controls': doc == null || exporting ? const <Json>[] : controls.describe(),
      // Export mode streams one photo at a time so state.json stays O(1) across large batches.
      'saved': exporting ? (_lastSaved == null ? const <String>[] : <String>[_lastSaved!]) : _saved,
    };
    final written = File('$folder/state.json.writing');
    await written.writeAsString(jsonEncode(state), flush: true);
    await written.rename('$folder/state.json');
    // The picture before the one on show may still be being read; older ones are done with.
    while (_spent.length > 1) {
      final old = File(_spent.removeAt(0));
      if (await old.exists()) await old.delete();
    }
  }
}
