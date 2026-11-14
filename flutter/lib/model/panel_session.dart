// Another app's panel on a photograph: the Lightroom Classic plug-in's
// (lightroom/Fotufilm.lrplugin/Panel.lua), which shows Fotufilm's controls and a picture inside
// Lightroom, as the DaVinci Resolve plug-in's controls are in Resolve's inspector. The plug-in
// starts a copy of this app hidden (`--panel=<request>`, the runner keeps its window out of
// sight) with a request of round_trip.dart's kind, and the two talk through the request's
// folder:
//
//   command-<n>.json   the plug-in's, numbered from 1 and taken in order:
//                        {"set": {"<id>": value, …}}   changes controls (panel_controls.dart)
//                        {"reset": true}               the film's starting edit
//                        {"apply": true}               exports every photograph of the request
//                        {"close": true}               ends the session
//   alive              rewritten by the plug-in while its panel is open: left alone for half a
//                      minute, the session ends, so a Lightroom that has gone leaves no app behind
//   state.json         this app's answer once the photograph is open and after each command:
//                        {"revision", "seq", "status", "error", "preview", "photo", "controls",
//                         "saved"}
//                      `seq` is the last command taken, `preview` the picture to show, `controls`
//                      the photograph's controls as they stand, `saved` the results written.
//                      `status` is "ready", an export's progress, or "done" once Apply has
//                      written what it could. It is written under another name and moved into
//                      place, so the plug-in never reads half of one.
//   preview-<n>.jpg    the shown photograph developed with its edit, `previewEdge` on its long
//                      edge; each replaces the one before.
//
// The panel shows the request's first photograph. Apply exports each of the request's
// photographs with that edit, keeping each one's own crop and straightening, to the result the
// request names (`RoundTrips.save`): a full-size 16-bit TIFF beside the original. The edit is
// kept with the photograph as any edit is, so the panel opens on it next time.
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'edit.dart';
import 'editor.dart';
import 'negative_document.dart';
import 'panel_controls.dart';

class PanelSession {
  PanelSession(this.editor, this.requestPath) : folder = File(requestPath).parent.path;

  final EditorModel editor;
  final String requestPath, folder;
  late final controls = PanelControls(editor);

  /// The long edge of the picture the panel shows.
  static const previewEdge = 720;

  /// How long the plug-in may go without a sign of life.
  static const patience = Duration(seconds: 30);

  /// The fields of an edit that belong to one photograph's framing, which Apply leaves each
  /// photograph its own.
  static const _framing = [
    'rotation', 'flip', 'straighten', 'perspectiveV', 'perspectiveH', 'cropShape', 'crop', //
    'ratio', 'selective',
  ];

  RoundTripRequest? _request;
  final _started = DateTime.now();
  int _seq = 0, _revision = 0, _previews = 0;
  String _status = 'ready';
  String? _error, _preview;
  final List<String> _saved = [], _spent = [];
  bool _closing = false;

  /// Runs the session to its end, then quits the app: this copy of it exists for the panel.
  Future<Never> run() async {
    // Nothing is on show here, so nothing develops for the screen.
    editor.renderer?.off = true;
    try {
      await serve();
    } catch (e) {
      _error = '$e';
      await _answer().catchError((_) {});
    }
    editor.keptEdits.flush();
    exit(0);
  }

  /// Opens the request's first photograph, answers, and takes the plug-in's commands until it
  /// closes the session or goes quiet.
  Future<void> serve() async {
    try {
      _request = RoundTripRequest.parse(await File(requestPath).readAsString());
    } on RoundTripProblem catch (problem) {
      _error = problem.message;
    } on FileSystemException {
      _error = 'The request cannot be read.';
    }
    final request = _request;
    if (request != null) {
      editor.roundTrips.adopt(request);
      await _open(request.photos.first);
      if (editor.active == null) {
        _error = editor.error ?? '${request.photos.first.name} could not be opened.';
      } else {
        await _develop();
      }
    }
    await _answer();
    if (editor.active == null) return;
    while (!_closing) {
      final command = await _next();
      if (command == null) return;
      await _take(command);
      if (!_closing) await _answer();
    }
  }

  Future<void> _open(RoundTripPhoto photo) => editor.openFiles(
      [PhotoFile(photo.name, path: photo.source, negative: photo.negative)]);

  /// The plug-in's next command, once it is there; null when the plug-in has gone.
  Future<Json?> _next() async {
    final file = File('$folder/command-${_seq + 1}.json');
    for (var waited = 0;; waited++) {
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
    final path = '$folder/preview-${++_previews}.jpg';
    editor.error = null;
    final saved = await editor.exporter.exportTo(doc, path,
        type: 'image/jpeg', metadata: 'strip', title: 'Preview', maxEdge: previewEdge);
    if (saved == null) {
      _error = editor.error ?? 'The picture could not be developed.';
      return;
    }
    if (_preview != null) _spent.add(_preview!);
    _preview = path;
  }

  /// Apply: every photograph of the request exported with the shown one's edit, each keeping
  /// its own framing. The answer after each says how far it is.
  Future<void> _apply() async {
    final request = _request!, shown = editor.active;
    if (shown == null) return;
    final edit = copyEdit(editor.edit);
    final failed = <String>[];
    for (final (i, photo) in request.photos.indexed) {
      _status = request.photos.length == 1
          ? 'Exporting ${photo.name}'
          : 'Exporting ${photo.name} · ${i + 1} of ${request.photos.length}';
      await _answer();
      PhotoDocument? doc = shown;
      if (i > 0) {
        await _open(photo);
        doc = editor.documents.where((d) => d.path == photo.source).firstOrNull;
        if (doc != null && editor.active == doc) {
          editor.restore({
            ...edit,
            for (final field in _framing) field: doc.edit[field],
          });
        }
      }
      editor.error = null;
      final saved = doc == null ? null : await editor.roundTrips.save(doc);
      if (saved != null) {
        _saved.add(photo.result);
      } else {
        failed.add('${photo.name} was not exported. ${editor.error ?? ''}'.trim());
      }
      if (i > 0 && doc != null) await editor.closeDocument(editor.documents.indexOf(doc));
    }
    _status = 'done';
    if (failed.isNotEmpty) _error = failed.join(' ');
  }

  /// Writes the session's state for the plug-in, whole at every moment, and clears away the
  /// pictures it has moved on from.
  Future<void> _answer() async {
    final doc = editor.active;
    final state = {
      'revision': ++_revision,
      'seq': _seq,
      'status': _status,
      'error': _error,
      'preview': _preview,
      'photo': doc == null
          ? null
          : {
              'name': doc.name,
              'negative': isNegative(doc.edit),
              'count': _request?.photos.length ?? 1,
            },
      'controls': doc == null ? const <Json>[] : controls.describe(),
      'saved': _saved,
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
