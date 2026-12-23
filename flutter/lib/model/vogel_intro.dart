// Fotufilm 2.0's one-time word at launch to people who used an earlier version: Vogel is the new
// engine and now the default. Where the host still offers Halide, the engine they had, it asks
// which to develop on; on Android, whose 2.0 has Vogel alone, it only says so. Someone new to
// Fotufilm simply starts on Vogel.
import 'package:flutter/foundation.dart';

import 'app_dialogs.dart';
import 'editor.dart';

class VogelIntro extends ChangeNotifier {
  VogelIntro(this.editor);
  final EditorModel editor;

  /// Kept once the dialog is answered or need not be shown; not a setting, so Reset All
  /// Settings does not bring it back.
  static const seenKey = 'vogelIntroSeen';

  VoidCallback? _then;

  /// Whether the host offers both engines, so there is something to choose.
  bool get offersChoice => _offers('halide') && _offers('vogel');

  bool _offers(String id) => editor.renderEngines.any((e) => e['id'] == id);

  /// Android had Halide before 2.0 and has only Vogel now. Windows never had another engine, and
  /// the browser's visitors did not install an earlier version.
  bool get _replacedHalide =>
      !kIsWeb &&
      defaultTargetPlatform == TargetPlatform.android &&
      _offers('vogel') &&
      !_offers('halide');

  /// At launch, after the engine is adopted: shows the dialog where it should, and runs `then`
  /// (the other launch offers) once it is answered, or straight away where it is not shown.
  void launch({VoidCallback? then}) {
    if (_shouldShow()) {
      _then = then;
      editor.dialogs.request(AppDialog.vogelIntro);
    } else {
      then?.call();
    }
  }

  bool _shouldShow() {
    final settings = editor.settings;
    if (settings.get<bool>(seenKey) == true) return false;
    if (!offersChoice && !_replacedHalide) return false;
    final chosen = settings.isStored('renderEngine');
    final engine = settings.get<String>('renderEngine');
    if (!settings.keptBefore || (chosen && engine == 'vogel')) {
      // New to Fotufilm, or already chose Vogel: nothing to say, now or later.
      settings.set(seenKey, true);
      return false;
    }
    // The default could not start Vogel on this device this time: not the moment to offer it.
    if (!editor.isVogelEngine && !(chosen && offersChoice)) return false;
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

  /// Continue, where there is nothing to choose.
  void acknowledge() {
    editor.settings.set(seenKey, true);
    editor.dialogs.close(AppDialog.vogelIntro);
    _resume();
  }

  /// Closed without an answer (another dialog took its place, or Android's Back): a question is
  /// asked again next launch, while word of the new engine has been given.
  void dialogClosed() {
    if (!offersChoice) editor.settings.set(seenKey, true);
    _resume();
  }

  void _resume() {
    final then = _then;
    _then = null;
    then?.call();
  }
}
