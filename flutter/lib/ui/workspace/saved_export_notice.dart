// What an export just saved: a dark card at the window's foot with Open (the system's viewer for
// it), Show in Finder and Dismiss. Export All saved many files, so only Show in Finder is offered
// for it. In a browser the export is a download, so only Dismiss is. The card keeps to the window's
// width: a long filename is cut short, so the buttons stay in reach on a phone.
import 'package:flutter/widgets.dart';

import '../../app/host_window.dart';
import '../../model/editor.dart';
import '../../model/export.dart' show SavedExport;
import '../kit/kit.dart';
import '../theme/theme.dart';

class SavedExportNotice extends StatelessWidget {
  const SavedExportNotice({super.key, required this.editor});
  final EditorModel editor;

  @override
  Widget build(BuildContext context) {
    final saved = editor.exporter.saved;
    if (saved == null) return const SizedBox.shrink();
    return Positioned(
        // Over the library, clear of the picked photos' bar.
        bottom: editor.library.open ? 88 : 24,
        left: 16,
        right: 16,
        child: Appear(key: ValueKey(saved), rise: 8, child: _saved(context, saved)));
  }

  static Widget _card(Widget child) => Container(
        padding: const EdgeInsets.all(16),
        decoration: BoxDecoration(
          color: const Color(0xFF222222),
          border: Border.all(color: const Color(0xFF666666)),
          borderRadius: BorderRadius.circular(8),
        ),
        child: child,
      );

  Widget _saved(BuildContext context, SavedExport saved) => Center(
        // The card is dark in either appearance, and so are its buttons.
        child: PaletteScope(palette: Palette.darkPalette, child: _card(Row(mainAxisSize: MainAxisSize.min, children: [
            Flexible(
                child: Text(
                    saved.to == null
                        ? 'Saved ${saved.filename}'
                        : 'Exported ${saved.filename} to ${saved.to}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: editorText(context, color: const Color(0xFFFFFFFF)))),
            const SizedBox(width: 16),
            if (HostWindow.showsFiles) ...[
              if (saved.count == null) ...[
                PillButton('Open', onPressed: () => HostWindow.openFile(saved.path)),
                const SizedBox(width: 16),
              ],
              PillButton(HostWindow.revealLabel,
                  onPressed: () => HostWindow.reveal([saved.path])),
              const SizedBox(width: 16),
            ],
            PillButton('Dismiss', onPressed: editor.exporter.dismissSaved),
          ]))),
      );
}
