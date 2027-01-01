// What an export just saved: a dark card at the window's foot with Open (the system's viewer for
// it), Show in Finder and Dismiss. Export All saved many files, so only Show in Finder is offered
// for it. In a browser the export is a download, so only Dismiss is. The card keeps to the window's
// width: a long filename is cut short, so the buttons stay in reach on a phone. It goes by itself
// after a while in front of someone.
import 'dart:async';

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
    return Positioned(
      // Over the library, clear of the picked photos' bar.
      bottom: editor.library.open ? 88 : 24,
      left: 16,
      right: 16,
      child: SpringPresence(
        appears: true,
        arriving: Springs.quick,
        leaving: Springs.quick,
        builder: (context, shown, child) => FadeTransition(
          opacity: shown.drive(springUnit),
          child: AnimatedBuilder(
            animation: shown,
            builder: (context, child) =>
                Transform.translate(offset: Offset(0, 8 * (1 - shown.value)), child: child),
            child: child,
          ),
        ),
        child: saved == null
            ? null
            : _SavedCard(key: ValueKey(saved), editor: editor, saved: saved),
      ),
    );
  }
}

class _SavedCard extends StatefulWidget {
  const _SavedCard({super.key, required this.editor, required this.saved});
  final EditorModel editor;
  final SavedExport saved;

  @override
  State<_SavedCard> createState() => _SavedCardState();
}

class _SavedCardState extends State<_SavedCard> {
  /// How long it stays once nothing holds it.
  static const _stay = Duration(seconds: 8);

  late final AppLifecycleListener _lifecycle;
  Timer? _leave;
  bool _pointed = false;

  @override
  void initState() {
    super.initState();
    _lifecycle = AppLifecycleListener(onStateChange: (_) => _wait());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _wait();
  }

  @override
  void dispose() {
    _leave?.cancel();
    _lifecycle.dispose();
    super.dispose();
  }

  /// Counts from the start again. It stays while the pointer is on it, while another app is in
  /// front (a long export is often left to itself), and for assistive technology, which may take
  /// longer to reach its buttons.
  void _wait() {
    _leave?.cancel();
    final state = WidgetsBinding.instance.lifecycleState;
    final away = state != null && state != AppLifecycleState.resumed;
    if (_pointed || away || (MediaQuery.maybeAccessibleNavigationOf(context) ?? false)) return;
    _leave = Timer(_stay, () {
      final exporter = widget.editor.exporter;
      if (identical(exporter.saved, widget.saved)) exporter.dismissSaved();
    });
  }

  void _point(bool on) {
    _pointed = on;
    _wait();
  }

  @override
  Widget build(BuildContext context) {
    final saved = widget.saved;
    return Center(
      child: MouseRegion(
        onEnter: (_) => _point(true),
        onExit: (_) => _point(false),
        // The card is dark in either appearance, and so are its buttons.
        child: PaletteScope(
          palette: Palette.darkPalette,
          child: Container(
            padding: const EdgeInsets.all(16),
            decoration: BoxDecoration(
              color: const Color(0xFF222222),
              border: Border.all(color: const Color(0xFF666666)),
              borderRadius: BorderRadius.circular(8),
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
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
              PillButton('Dismiss', onPressed: widget.editor.exporter.dismissSaved),
            ]),
          ),
        ),
      ),
    );
  }
}
