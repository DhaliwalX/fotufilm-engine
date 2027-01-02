// Portrait mode: the photograph taken again through another lens before the film sees it. The edit's
// `portrait` says which lens, how far open and where it is focused; the engine reads the depth, finds
// a face to focus on until a point is clicked, and answers each render with what it did (`portrait`).
// The depth view and a depth model's download are the tool's own.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'editor.dart';
import 'negative_document.dart' show offersPanel;
import 'selective.dart' show frameSamplePoint;

/// A point of the photograph inside its print frame as a point on the shown picture: the way back from
/// [frameSamplePoint]. Null where a film border leaves it out.
List<double>? frameShownPoint(List<double> point, Map? plan) {
  final placement = plan?['placement'] as Map?;
  if (placement == null) return point;
  final size = placement['size'] as Map, image = placement['image'] as Map;
  double n(Map m, String key) => (m[key] as num).toDouble();
  var [x, y] = point;
  if (plan?['cropFraction'] case final Map crop) {
    x = (x - n(crop, 'x')) / n(crop, 'width');
    y = (y - n(crop, 'y')) / n(crop, 'height');
  }
  if (!(x >= 0 && x <= 1 && y >= 0 && y <= 1)) return null;
  return [
    (n(image, 'x') + x * n(image, 'width')) / n(size, 'width'),
    (n(size, 'height') - n(image, 'y') - n(image, 'height') + y * n(image, 'height')) / n(size, 'height'),
  ];
}

/// An f-number as a lens is marked: f/1.4, f/2, f/11.
String fNumber(double f) => 'f/${f < 9.95 ? f.toStringAsFixed(1).replaceAll('.0', '') : f.round()}';

/// A distance as a photographer says it.
String focusDistance(double metres) => metres >= 200
    ? '∞'
    : metres >= 10
        ? '${metres.round()} m'
        : metres >= 1
            ? '${metres.toStringAsFixed(1)} m'
            : '${(metres * 100).round()} cm';

class PortraitTool extends ChangeNotifier {
  PortraitTool(this.editor) {
    editor.renderOptionSources.add(_options);
    editor.addListener(_follow);
  }

  final EditorModel editor;

  /// Whether the picture shows the distances instead (the render's `portraitDepth`).
  bool showDepth = false;

  /// The depth models and how each stands (`depthModels`); empty until asked.
  List<Json> models = const [];

  /// The model being downloaded to be used when it is here.
  String? _awaited;
  Timer? _poll;
  bool _asked = false;

  /// Until when to keep asking how the model in use stands, after something that may open one.
  DateTime _watched = DateTime(0);

  /// The photograph whose portrait has been followed from the start.
  PhotoDocument? _followed;
  bool _gone = false;

  /// The catalogue's labels (generated/controls.js `PORTRAIT`).
  Json get spec => editor.catalogue.module['PORTRAIT'] as Json;

  Json get _capability => (editor.engine?.capabilities['portrait'] as Map?)?.cast() ?? const {};

  /// The engine's lenses: {id, name, focalLength, maxAperture}.
  List<Json> get lenses => ((_capability['lenses'] as List?) ?? const []).cast<Json>();
  bool get available => lenses.isNotEmpty;

  bool get canUse {
    final doc = editor.active;
    return available && doc != null && !doc.isMovie && offersPanel(editor.edit, Panel.portrait.id);
  }

  bool get open => editor.panel == Panel.portrait;

  /// The edit's portrait, or one that is off.
  Json get settings {
    final saved = editor.edit['portrait'];
    return saved is Map ? Map<String, dynamic>.of(saved.cast()) : {'enabled': false};
  }

  bool get enabled => settings['enabled'] == true;

  Json get lens => lenses.firstWhere((l) => l['id'] == settings['lens'], orElse: () => lenses.first);

  /// The f-number in use: the edit's, as far as the lens opens.
  double get aperture => math.max(
      (settings['aperture'] as num? ?? 0).toDouble(), (lens['maxAperture'] as num).toDouble());

  /// Steps of a third of a stop from wide open.
  int get apertureStep =>
      (6 * math.log(aperture / (lens['maxAperture'] as num)) / math.ln2).round().clamp(0, apertureSteps);
  int get apertureSteps =>
      (6 * math.log((spec['smallestAperture'] as num) / (lens['maxAperture'] as num)) / math.ln2).round();
  double apertureAt(num step) => (lens['maxAperture'] as num) * math.pow(2, step / 6).toDouble();

  double get assumedFocalLength => (_capability['assumedFocalLength'] as num? ?? 26).toDouble();

  /// The depth model in use, as the engine picks it: the edit's, or for none and for one that cannot be had
  /// here the first that is ready, or else the first that can be downloaded.
  String get model {
    final offered = models.where((m) => m['state'] != 'unavailable');
    final chosen = offered.where((m) => m['id'] == settings['model']).firstOrNull ??
        offered.where((m) => m['state'] == 'ready').firstOrNull ??
        offered.firstOrNull;
    return chosen?['id'] as String? ?? '';
  }

  /// The model in use while it is still to be downloaded; the photograph shows without the lens until then.
  Json? get missing {
    final state = modelState(model);
    return state == null || state['state'] == 'ready' ? null : state;
  }

  /// How closely the model looks: the choices it gives, its default first, and the one in use.
  List<String> get efforts => ((modelState(model)?['efforts'] as List?) ?? const []).cast<String>();
  String? get effort =>
      efforts.contains(settings['effort']) ? settings['effort'] as String : efforts.firstOrNull;

  /// What the shown picture's render said of its portrait: point, framed, found, metres, focalLength,
  /// focalLengthStated.
  Json? get shown => enabled ? (editor.active?.shownAnswer?['portrait'] as Map?)?.cast() : null;

  /// A click on the photograph focuses there.
  bool get focusing => open && enabled && canUse;

  /// The colours the depth view comes in, and the one in use, which the app remembers.
  List<Json> get depthColorSchemes => (spec['depthColorSchemes'] as List).cast<Json>();
  String get depthColors {
    final kept = editor.settings.get<String>('portraitDepthColors');
    return (depthColorSchemes.where((c) => c['id'] == kept).firstOrNull ?? depthColorSchemes.first)['id'] as String;
  }

  void setDepthColors(String id) {
    if (depthColors == id) return;
    editor.settings.set('portraitDepthColors', id);
    notifyListeners();
    editor.renderer?.schedule();
  }

  /// How far around outlines to look, as the slider says it.
  Json get _edges => spec['edges'] as Json;
  double get edges => settings['edges'] is num
      ? (settings['edges'] as num) * (_edges['max'] as num).toDouble()
      : (_edges['def'] as num).toDouble();
  void setEdges(double value) => change(
      {'edges': value == _edges['def'] ? null : value / (_edges['max'] as num)}, group: 'portrait-edges');

  /// The name of the model the system is making ready for the first time, while a picture waits for it.
  String? get preparing {
    final state = enabled ? modelState(model) : null;
    return state?['preparing'] == true ? state!['name'] as String? : null;
  }

  Json _options(PhotoDocument doc) => {
        if (open && showDepth && enabled) ...{'portraitDepth': true, 'portraitDepthColors': depthColors},
        // The same edit looks different once its model is here, so a picture made before is not kept.
        if (enabled && missing != null) 'portraitWaits': true,
      };

  void _follow() {
    if (!open && showDepth) showDepth = false;
    if (open && !_asked && available) {
      _asked = true;
      unawaited(refreshModels());
    }
    if (!open) _asked = false;
    final doc = canUse && enabled ? editor.active : null;
    if (doc == _followed) return;
    _followed = doc;
    if (doc != null) _watch();
  }

  /// Follows the model in use, which the system may have to make ready first.
  void _watch() {
    _watched = DateTime.now().add(const Duration(seconds: 3));
    unawaited(refreshModels());
  }

  /// Changes the portrait; changes under one `group` (a slider being dragged) make one step.
  void change(Json value, {String? group}) {
    final next = {...settings, ...value};
    if (group == null) {
      editor.change({'portrait': next});
    } else {
      editor.patch({'portrait': next}, group: group);
    }
    if (enabled && const ['model', 'effort'].any(value.containsKey)) _watch();
  }

  void setEnabled(bool on) {
    if (!on) showDepth = false;
    change({'enabled': on, if (on && settings['lens'] == null) 'lens': lenses.first['id']});
  }

  void setShowDepth(bool on) {
    if (showDepth == on) return;
    showDepth = on;
    notifyListeners();
    editor.renderer?.schedule();
  }

  /// Focuses on `at`, a point on the shown picture from 0 to 1 each way. It is kept on the photograph
  /// itself, so a crop or a turn leaves the focus where it is.
  Future<void> focusAt(List<double> at) async {
    final doc = editor.active, engine = editor.engine, request = doc?.shownRequest;
    if (doc == null || engine == null || request == null || !focusing) return;
    final point = frameSamplePoint(at, doc.shownAnswer?['framePlan'] as Map?);
    if (point == null) return;
    try {
      final answer = await engine.callAside('portraitPoint', {'render': request, 'point': point});
      if (answer.json['point'] case final List focus when editor.active == doc && focusing) {
        change({'focus': focus});
      }
    } catch (e) {
      editor.error = '$e';
      notifyListeners();
    }
  }

  // ── Depth models ─────────────────────────────────────────────────────────────────────────

  Json? modelState(String id) => models.where((m) => m['id'] == id).firstOrNull;

  /// The model whose download the panel shows, or what went wrong with it.
  Json? get pending {
    final state = _awaited == null ? null : modelState(_awaited!);
    return const ['downloading', 'installing', 'failed'].contains(state?['state']) ? state : null;
  }

  /// Asks how the models stand, and has the one in use made ready for a photograph of this shape.
  Future<void> refreshModels() {
    final doc = editor.active, turned = (editor.edit['rotation'] as num? ?? 0).toInt().isOdd;
    return _models('depthModels', settings['model'] as String?, {
      if (doc != null) 'tall': turned ? doc.width > doc.height : doc.height > doc.width,
      'effort': ?settings['effort'],
    });
  }

  /// Uses a depth model, downloading it first where it is not here yet.
  Future<void> chooseModel(String id) async {
    if (modelState(id)?['state'] != 'ready') {
      _awaited = id;
      return _models('installDepthModel', id);
    }
    _awaited = null;
    change({'model': id});
  }

  Future<void> cancelDownload() async {
    final id = _awaited;
    _awaited = null;
    if (id != null) await _models('cancelDepthModel', id);
  }

  Future<void> _models(String method, [String? id, Json more = const {}]) async {
    _poll?.cancel();
    final was = preparing;
    try {
      final answer = await editor.engine!.callAside(method, {'model': ?id, ...more});
      models = ((answer.json['models'] as List?) ?? const []).cast<Json>();
    } catch (e) {
      _awaited = null;
      editor.error = '$e';
    }
    if (_gone) return;
    _poll?.cancel();  // another call's
    final awaited = _awaited == null ? null : modelState(_awaited!);
    if (awaited?['state'] == 'ready') {
      _awaited = null;
      if (awaited!['id'] == model) {
        editor.renderer?.schedule();
        _watch();
      } else {
        change({'model': awaited['id']});
      }
    }
    if (models.any((m) => const ['downloading', 'installing'].contains(m['state']))) {
      _poll = Timer(const Duration(milliseconds: 300), refreshModels);
    } else if (preparing != null || DateTime.now().isBefore(_watched)) {
      _poll = Timer(const Duration(milliseconds: 500), refreshModels);
    }
    // It lies over the picture, which listens to the editor.
    if (preparing != was) editor.notify();
    notifyListeners();
  }

  @override
  void dispose() {
    _gone = true;
    _poll?.cancel();
    super.dispose();
  }
}
