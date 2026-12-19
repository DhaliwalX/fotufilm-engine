// Which of the inspector's sections are open. Each starts as its panel builds it, the everyday
// ones open and the rest folded; one opened or folded by hand stays so on this device, through a
// change of panel, film or photograph, until it is put back as it started.
import 'settings.dart';

class SectionFolds {
  SectionFolds(this._settings);
  final AppSettings _settings;

  /// Where the choices are kept: a section's id against whether it is open.
  static const key = 'inspectorSections';

  Map<String, bool> get _kept => {
        for (final MapEntry(:key, :value) in (_settings.get<Map>(key) ?? const {}).entries)
          if (key is String && value is bool) key: value,
      };

  /// Whether section `id` is open: as it was left, else as it starts.
  bool isOpen(String id, {required bool initially}) => _kept[id] ?? initially;

  /// Section `id` opened or folded by hand. One back as it starts is no longer kept.
  void set(String id, bool open, {required bool initially}) {
    final kept = _kept;
    if (open == initially) {
      kept.remove(id);
    } else {
      kept[id] = open;
    }
    _settings.set(key, kept.isEmpty ? null : kept);
  }
}
