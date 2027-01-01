// What the viewer is doing with its photograph, said at the top of the canvas: opening it, Auto
// Adjust, print timing, or its first develop.
import 'package:flutter/widgets.dart';

import '../../model/editor.dart';
import 'overlays.dart';

class ViewerProgress extends StatelessWidget {
  /// One for the app, whose turning ring goes on between the canvas and the picture over it.
  ViewerProgress({required this.editor}) : super(key: _key);
  static final _key = GlobalKey(debugLabel: 'viewer progress');
  final EditorModel editor;

  @override
  Widget build(BuildContext context) =>
      ListenableBuilder(listenable: editor, builder: (context, _) => Stack(children: [?_pill()]));

  Widget? _pill() {
    final auto = editor.auto.status, timing = editor.printTiming, renderer = editor.renderer;
    final doc = editor.scan.looking ? null : editor.active;
    if (editor.status case final status?) {
      return StatusPill(
          text: status,
          part: editor.importPart,
          // A picture on its way here says as much.
          waits: editor.library.handoff != null,
          onCancel: editor.importing ? editor.cancelImport : null);
    }
    if (auto != null) return StatusPill(text: auto);
    if (timing.status case final status?) {
      return StatusPill(
          text: status,
          working: timing.busy,
          onCancel: timing.activeTool ? timing.cancel : null);
    }
    // A photograph's first develop: until it is done there is little or nothing to see.
    if (renderer == null || doc == null || editor.error != null || renderer.hasPicture(doc)) {
      return null;
    }
    return ValueListenableBuilder(
      valueListenable: renderer.working,
      builder: (_, working, _) => working
          ? StatusPill(key: ValueKey(doc), text: 'Developing ${doc.name}…', waits: true)
          : const Positioned(top: 0, left: 0, child: SizedBox.shrink()),
    );
  }
}
