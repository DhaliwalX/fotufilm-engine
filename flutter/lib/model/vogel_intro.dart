// Fotufilm 2.0's one-time question to people who used an earlier version: develop on Vogel, the new
// engine and now the default, or keep Halide, the engine they had. It is asked once, at launch,
// only where the host offers both engines; someone new to Fotufilm simply starts on the default.
import 'package:flutter/foundation.dart';

import 'app_dialogs.dart';
import 'editor.dart';

class VogelIntro extends ChangeNotifier {
  VogelIntro(this.editor);
  final EditorModel editor;

  /// Kept once the question is answered or need not be asked; not a setting, so Reset All
  /// Settings does not ask it again.
  static const seenKey = 'vogelIntroSeen';

  VoidCallback? _then;

  /// At launch, after the engine is adopted: asks where it should, and runs `then` (the other
  /// launch offers) once it is answered, or straight away where it is not asked.
  void launch({VoidCallback? then}) {
    if (_shouldAsk()) {
      _then = then;
      editor.dialogs.request(AppDialog.vogelIntro);
    } else {
      then?.call();
    }
  }

  bool _shouldAsk() {
    final settings = editor.settings;
    if (settings.get<bool>(seenKey) == true) return false;
    final offered = {for (final e in editor.renderEngines) e['id']};
    if (!offered.contains('halide') || !offered.contains('vogel')) return false;
    final chosen = settings.isStored('renderEngine');
    final engine = settings.get<String>('renderEngine');
    if (!settings.keptBefore || (chosen && engine == 'vogel')) {
      // New to Fotufilm, or already chose Vogel: nothing to ask, now or later.
      settings.set(seenKey, true);
      return false;
    }
    // The default could not start Vogel on this Mac this time: not the moment to offer it.
    if (!chosen && !editor.isVogelEngine) return false;
    return editor.dialogs.open == null;
  }

  /// The answer: `vogel` or `halide`, kept as the Settings choice and switched to now.
  Future<void> choose(String id) async {
    editor.settings
      ..set(seenKey, true)
      ..set('renderEngine', id);
    editor.dialogs.close(AppDialog.vogelIntro);
    _resume();
    if (editor.activeRenderEngine != id) await editor.setRenderEngine(id);
  }

  /// Closed without an answer (another dialog took its place): asked again next launch.
  void dialogClosed() => _resume();

  void _resume() {
    final then = _then;
    _then = null;
    then?.call();
  }
}
