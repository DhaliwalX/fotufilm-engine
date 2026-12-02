// Eyedropper overlay for picking a neutral grey/white patch on the print to balance its colour.
import 'package:flutter/widgets.dart';

import '../../model/editor.dart';

class PrintBalanceSampler extends StatelessWidget {
  const PrintBalanceSampler({super.key, required this.editor});
  final EditorModel editor;

  @override
  Widget build(BuildContext context) => MouseRegion(
        cursor: SystemMouseCursors.precise,
        child: LayoutBuilder(builder: (context, constraints) {
          final size = Size(constraints.maxWidth, constraints.maxHeight);
          return GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: (d) {
              if (size.width <= 0 || size.height <= 0) return;
              editor.printTiming.sampleBalance(Offset(
                d.localPosition.dx / size.width,
                d.localPosition.dy / size.height,
              ));
            },
          );
        }),
      );
}
