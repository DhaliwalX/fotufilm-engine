// A photograph's controls as a list another app's panel can draw, and their changes taken back:
// the Lightroom Classic plug-in's panel (lightroom/Fotufilm.lrplugin/Panel.lua) shows the list in
// Lightroom, as the DaVinci Resolve plug-in shows its controls in Resolve's inspector.
//
// Every control the list ever holds is in it from the start, so a panel is laid out once: what a
// film, a medium or a scanned negative does not offer is there with `available` false, and comes
// and goes as the edit changes. Each is `{id, title, tab, section, kind, value, available}`, with
// `choices` (`{id, title}`) for a menu and `min`, `max`, `step`, `default`, `unit` and `readout`
// (what the value is multiplied by to show it) for a slider. The values, ranges and choices are
// the editor's own, so the panel asks for nothing the inspector could not.
//
// The canvas tools (crop, selections), the lens filters and the curves have no row here: they
// are the editor's, a round trip away (round_trip.dart).
import 'catalogue.dart';
import 'editor.dart';
import 'negative_document.dart';
import 'saved_edits.dart' show fixedStockSettings;

/// The Output medium's choice that follows the film, and the Film's that is none.
const _matchFilm = 'match-film';
const _noFilm = 'none';

/// The lights a scan can be made under (the inspector's Scanned Under).
const _scanLights = [
  ('white', 'White LED Panel'),
  ('screen', 'Phone or Tablet Screen'),
  ('halogen', 'Halogen Lamp'),
  ('rgb', 'Red, Green and Blue LEDs'),
];

class PanelControls {
  PanelControls(this.editor);
  final EditorModel editor;

  Catalogue get _catalogue => editor.catalogue;

  static Json _menu(String id, String title, String tab, String section, Object? value,
          Iterable<(String, String)> choices,
          {bool available = true}) =>
      {
        'id': id,
        'title': title,
        'tab': tab,
        'section': section,
        'kind': 'menu',
        'value': value,
        'choices': [
          for (final (id, title) in choices) {'id': id, 'title': title},
        ],
        'available': available,
      };

  static Json _slider(String id, String title, String tab, String section,
          {required num value,
          required num min,
          required num max,
          required num step,
          required num def,
          String unit = '',
          bool available = true}) =>
      {
        'id': id,
        'title': title,
        'tab': tab,
        'section': section,
        'kind': 'slider',
        'value': value,
        'min': min,
        'max': max,
        'step': step,
        'default': def,
        'unit': unit,
        // A share is kept as a fraction and shown as a percentage.
        'readout': unit == '%' ? 100 : 1,
        'available': available,
      };

  static Json _toggle(String id, String title, String tab, String section, bool value,
          {bool available = true}) =>
      {
        'id': id,
        'title': title,
        'tab': tab,
        'section': section,
        'kind': 'toggle',
        'value': value,
        'available': available,
      };

  /// A slider's step where its control names none: fine enough for two hundred places.
  static num _step(num min, num max, List stops) {
    if (stops.length > 1) {
      var least = double.infinity;
      for (var i = 1; i < stops.length; i++) {
        final gap = ((stops[i] as num) - (stops[i - 1] as num)).abs().toDouble();
        if (gap > 0 && gap < least) least = gap;
      }
      if (least.isFinite) return least;
    }
    final span = (max - min).abs();
    return span <= 4
        ? 0.01
        : span <= 40
            ? 0.1
            : 1;
  }

  /// The shown photograph's controls, in the order a panel lists them.
  List<Json> describe() {
    final edit = editor.edit, stock = editor.selectedStock;
    final negative = isNegative(edit), printed = printsNegative(edit);
    final hasFilm = edit['stock'] != null;
    final fixed = fixedStockSettings(stock);
    final params = (edit['params'] as Map?) ?? const {};
    final profile = (edit['profile'] as Map?) ?? const {};
    final reading = edit['negative'] as Json?;
    final sections = {
      for (final s in ((_catalogue.module['SETTINGS_SECTIONS'] as List?) ?? const []).cast<Json>())
        s['id'] as String: s['title'] as String,
    };
    Json control(String field) => _catalogue.control(field);

    // ── The film ────────────────────────────────────────────────────────────────────────
    final sceneLight = control('sceneLight');
    final halationModel = control('halationModel');
    final media = ((stock?['media'] as List?) ??
            const [
              {'id': 'screen', 'name': 'Digital Reference'},
            ])
        .cast<Map>();
    final canMatchFilm = stock?['filmMedium'] != null && stock?['reflectionPrint'] != true;
    final medium = (edit['medium'] ?? stock?['defaultMedium'] ?? 'screen') as String;
    final screen = media.where((m) => m['id'] == 'screen').firstOrNull;
    final conversion = _catalogue.screenConversion;

    return [
      _menu('stock', control('stock')['title'] as String, 'Film', 'Film', edit['stock'] ?? _noFilm, [
        (_noFilm, 'Normal'),
        for (final s in editor.stocks) (s['id'] as String, s['name'] as String),
      ]),
      _menu('format', 'Format', 'Film', 'Film', edit['format'] ?? _matchFilm, [
        (_matchFilm, 'Match Film'),
        for (final f in _catalogue.filmFormats) (f['id'] as String, f['name'] as String),
      ], available: hasFilm && !negative),
      // A scanned negative's reading: what it was scanned under, and what it is balanced on.
      _menu('negative:scanLight', 'Scanned Under', 'Film', 'Scan',
          reading?['scanLight'] ?? 'white', _scanLights,
          available: negative && readsModel(reading)),
      _menu('negative:balance', 'Balance', 'Film', 'Scan', balanceOf(reading), [
        ('frame', 'Frame'),
        if (balanceOf(reading) == 'roll') ('roll', 'Roll'),
        ('none', 'None'),
      ], available: negative && readsModel(reading)),
      _menu('halationModel', halationModel['title'] as String, 'Film', sections['filmHalation'] ?? 'Glow',
          edit['halationModel'] ?? 'legacy', [
        for (final c in ((halationModel['choices'] as List?) ?? const []).cast<Json>())
          (c['id'] as String, c['label'] as String),
      ], available: hasFilm && !negative && !fixed && !editor.isVogelEngine),
      ..._profileControls('film', 'Film', sections,
          available: hasFilm && !negative && !fixed, profile: profile),

      // ── The light ───────────────────────────────────────────────────────────────────────
      _menu('sceneLight', sceneLight['title'] as String, 'Light', 'Source Illuminant',
          edit['sceneLight'] ?? 'unspecified', [
        for (final c in ((sceneLight['choices'] as List?) ?? const []).cast<Json>())
          (c['id'] as String, c['label'] as String),
      ], available: !printed),
      for (final s in _catalogue.sliders)
        _slider(
          'param:${s.key}',
          s.label,
          'Light',
          const {'Shadows', 'Midtones', 'Highlights'}.contains(s.group)
              ? 'Grade · ${s.group}'
              : s.group,
          value: (params[s.key] as num?) ?? s.def,
          min: s.min,
          max: s.max,
          step: s.step,
          def: s.def,
          unit: s.unit,
          available: (s.availability != 'film' || (hasFilm && !printed)) &&
              (s.key != 'sceneLightKelvin' || (!printed && edit['sceneLight'] == 'custom')),
        ),
      _toggle('localTone', control('localTone')['title'] as String, 'Light', 'Light',
          edit['localTone'] == true,
          available: !printed && !editor.isBrowser),
      _toggle('gradeSpace', control('gradeSpace')['title'] as String, 'Light', 'Output Levels',
          edit['gradeSpace'] == true),
      ..._profileControls('light', 'Light', sections,
          available: hasFilm && !printed && !fixed, profile: profile),

      // ── The print ───────────────────────────────────────────────────────────────────────
      _menu('medium', 'Output Medium', 'Print', sections['printPaper'] ?? 'Output',
          edit['mediumFollowsFilm'] == true && canMatchFilm ? _matchFilm : medium, [
        if (canMatchFilm) (_matchFilm, 'Match Film'),
        for (final m in media) (m['id'] as String, m['name'] as String),
      ], available: hasFilm),
      _menu('digitalReference', conversion['title'] as String, 'Print',
          sections['printPaper'] ?? 'Output',
          edit['digitalReference'] ?? conversion['default'], [
        for (final c in ((conversion['choices'] as List?) ?? const []).cast<Json>())
          (c['id'] as String, c['name'] as String),
      ], available: medium == 'screen' && screen?['screenConversions'] != null),
      ..._profileControls('print', 'Print', sections,
          available: hasFilm && !fixed, profile: profile),
    ];
  }

  /// The film's own controls of one catalogue group (`Catalogue.profileControls`), each as this
  /// film and medium have it.
  List<Json> _profileControls(String group, String tab, Map<String, String> sections,
      {required bool available, required Map profile}) {
    final edit = editor.edit, stock = editor.selectedStock;
    final out = <Json>[];
    for (final c in _catalogue.profileControls) {
      if (c['group'] != group) continue;
      final field = c['field'] as String, id = 'profile:$field';
      final active = Catalogue.profileControl(c, edit, stock);
      final offered = available &&
          Catalogue.profileControlAvailable(c, edit, stock,
              vogelOnly: editor.isVogelOnly,
              browser: editor.isBrowser,
              vogel: editor.isVogelEngine,
              halide: !editor.isVogelEngine);
      final section = sections[c['section']] ?? c['title'] as String;
      final value = profile[field] ?? Catalogue.profileDefault(active);
      switch (c['kind']) {
        case 'slider':
          final scale = (active['scale'] as Map?) ?? const {};
          final min = (scale['min'] as num?) ?? 0, max = (scale['max'] as num?) ?? 1;
          out.add(_slider(id, c['title'] as String, tab, section,
              value: value is num ? value : (scale['neutral'] as num?) ?? min,
              min: min,
              max: max,
              step: _step(min, max, (scale['stops'] as List?) ?? const []),
              def: (scale['neutral'] as num?) ?? min,
              unit: scale['unit'] == 'percent' ? '%' : Catalogue.unitSymbol(scale['unit']),
              available: offered));
        case 'menu':
          final choices = ((active['choices'] as List?) ?? const []).cast<Map>();
          out.add(_menu(id, c['title'] as String, tab, section, value, [
            for (final choice in choices)
              (choice['id'] as String, (choice['label'] ?? choice['name'] ?? choice['id']) as String),
          ], available: offered && choices.isNotEmpty));
        case 'toggle':
          out.add(_toggle(id, c['title'] as String, tab, section, value == true, available: offered));
      }
    }
    return out;
  }

  /// Sets the control `id` on the shown photograph, as its row in the inspector does. An id or a
  /// value this photograph has no use for changes nothing.
  void set(String id, Object? value) {
    if (editor.active == null) return;
    final stock = editor.selectedStock;
    switch (id) {
      case 'stock':
        if (value is! String) return;
        if (value != _noFilm && editor.stockById(value) == null) return;
        editor.chooseStock(value == _noFilm ? null : value);
      case 'format':
        if (value is String) editor.change({'format': value == _matchFilm ? null : value});
      case 'medium':
        if (value is! String) return;
        editor.change(value == _matchFilm
            ? {'medium': stock?['filmMedium'], 'mediumFollowsFilm': true}
            : {'medium': value, 'mediumFollowsFilm': false});
      case 'digitalReference' || 'sceneLight' || 'halationModel':
        if (value is String) editor.change({id: value});
      case 'localTone' || 'gradeSpace':
        if (value is bool) editor.change({id: value});
      case 'negative:scanLight':
        if (value is String) editor.negatives.read({'scanLight': value});
      case 'negative:balance':
        if (value is String) editor.negatives.read({'balance': value});
      default:
        if (id.startsWith('param:') && value is num) {
          editor
            ..setParam(id.substring(6), value.toDouble())
            ..endEdit();
        } else if (id.startsWith('profile:') && (value is num || value is String || value is bool)) {
          editor.setProfile(id.substring(8), value, grouped: false);
        }
    }
  }
}
