// The film format, on a slider: a stop for each gauge from the smallest frame to the largest,
// with the gauge's name where a number would be. It rests on the format the photograph follows,
// the camera's frame or the film's own; moved, it chooses another, and back on that stop it
// follows again.
import 'package:flutter/widgets.dart';

import '../../model/editor.dart';
import '../kit/kit.dart';

/// The format the photograph develops on with none chosen: the camera's frame where the file
/// records it, else the film's.
String? nativeFormat(EditorModel editor) =>
    editor.active?.sensorGauge ?? editor.selectedStock?['nativeFormat'] as String?;

/// The format the photograph develops on: the chosen one, else the one it follows.
String? followedFormat(EditorModel editor) =>
    editor.edit['format'] as String? ?? nativeFormat(editor);

class FormatSlider extends StatelessWidget {
  const FormatSlider({super.key, required this.editor});
  final EditorModel editor;

  static const _short = {
    '8mm': '8 mm',
    'super8': 'Super 8',
    '16mm': 'Super 16',
    'standard16': '16 mm',
    'academy35': '35 mm Academy',
    'super35': 'Super 35',
    '65mm': '65 mm',
    '35mm': '35 mm',
    '120': '120',
    '4x5': '4×5',
  };

  /// A format's name as the slider writes it.
  static String name(Json format) => _short[format['id']] ?? format['name'] as String;

  @override
  Widget build(BuildContext context) {
    final formats = editor.catalogue.filmFormats;
    int stop(String? id) {
      final at = formats.indexWhere((f) => f['id'] == id);
      return at < 0 ? 0 : at;
    }

    final native = nativeFormat(editor);
    final last = (formats.length - 1).toDouble();
    return AdjustmentRow(
      key: const ValueKey('format'),
      label: 'Format',
      value: stop(followedFormat(editor)).toDouble(),
      range: SliderRange(min: 0, max: last, step: 1, def: stop(native).toDouble()),
      named: (value) => name(formats[value.round().clamp(0, formats.length - 1)]),
      // One step of the history however many stops a drag crosses. The stop the photograph
      // follows by itself is no choice: it goes on following there.
      onChanged: (value) {
        final id = formats[value.round().clamp(0, formats.length - 1)]['id'] as String;
        editor.patch({'format': id == native ? null : id}, group: 'format');
      },
      onEnd: editor.endEdit,
    );
  }
}
