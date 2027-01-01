// The arrow beside Export: the last exports, newest first, each with its picture, its folder and
// when it was made. A click on one opens it, and the folder button shows it in the Finder; a batch
// is only shown. An export whose file has moved or been deleted says so.
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import '../../app/host_window.dart';
import '../../model/desk.dart' show deskMoment, photoCount;
import '../../model/editor.dart';
import '../../model/recent_exports.dart';
import '../kit/kit.dart';
import '../theme/theme.dart';

class RecentExportsButton extends StatelessWidget {
  const RecentExportsButton({super.key, required this.editor, this.size = Metrics.control});
  final EditorModel editor;
  final double size;

  @override
  Widget build(BuildContext context) => Builder(
        builder: (anchor) => QuietButton(
          icon: 'chevronDown',
          iconSize: 14,
          tooltip: 'Recent exports',
          opensMenu: true,
          size: size,
          onPressed: () => showAnchored(anchor, (_, close) => RecentExportsList(editor, close),
              alignEnd: true, width: 320),
        ),
      );
}

/// What the arrow opens.
class RecentExportsList extends StatelessWidget {
  const RecentExportsList(this.editor, this.close, {super.key});
  final EditorModel editor;
  final VoidCallback close;

  @override
  Widget build(BuildContext context) => PopoverSurface(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(4),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(8, 6, 8, 4),
              child: Text('Recent Exports',
                  style: editorText(context,
                      size: TextSizes.label, color: Palette.of(context).muted)),
            ),
            for (final export in editor.exporter.recent.list)
              _ExportRow(key: ValueKey(export), editor: editor, export: export, close: close),
          ]),
        ),
      );
}

class _ExportRow extends StatefulWidget {
  const _ExportRow({super.key, required this.editor, required this.export, required this.close});
  final EditorModel editor;
  final RecentExport export;
  final VoidCallback close;

  @override
  State<_ExportRow> createState() => _ExportRowState();
}

class _ExportRowState extends State<_ExportRow> with PointerTint {
  static const _edge = 128;

  /// What the file manager shows, and whether that has been looked for.
  String? _found;
  bool _looked = false;
  ui.Image? _picture;

  RecentExport get export => widget.export;

  @override
  void initState() {
    super.initState();
    _look();
  }

  Future<void> _look() async {
    final found = await export.find();
    if (!mounted) return;
    setState(() {
      _found = found;
      _looked = true;
    });
    if (found != export.path) return;
    // The export's time tells a file written over an earlier one from it.
    final picture = await widget.editor.library.thumbnails
        .request(export.path, maxEdge: _edge, stamp: export.at, wanted: () => mounted);
    if (mounted && picture != null) setState(() => _picture = picture);
  }

  void _reveal() {
    widget.close();
    HostWindow.reveal([_found!]);
  }

  void _open() {
    widget.close();
    HostWindow.openFile(_found!);
  }

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final gone = _looked && _found == null;
    final folder = export.folder.split('/').last;
    final title = export.isBatch ? photoCount(export.count!) : export.filename;
    final detail = gone
        ? 'Moved or deleted'
        : [if (folder.isNotEmpty) folder, exportAge(export.at, DateTime.now())].join(' · ');
    return Row(children: [
      Expanded(
        child: tinted(
          onTap: _found == null ? null : (export.isBatch ? _reveal : _open),
          label: '${export.isBatch ? HostWindow.revealLabel : 'Open'}: $title, $detail',
          radius: 5,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(
              color: hovered && _found != null ? palette.hover : null,
              borderRadius: BorderRadius.circular(5),
            ),
            child: Opacity(
              opacity: gone ? .45 : 1,
              child: Row(children: [
                SizedBox(
                  width: 42,
                  height: 32,
                  child: _picture == null
                      ? Center(
                          child: AppIcon(export.isBatch ? 'library' : 'print',
                              size: 18, color: palette.muted))
                      : RawImage(image: _picture, filterQuality: FilterQuality.medium),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: editorText(context, size: TextSizes.menu)),
                    const SizedBox(height: 2),
                    Text(detail,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: editorText(context, size: TextSizes.label, color: palette.muted)),
                  ]),
                ),
              ]),
            ),
          ),
        ),
      ),
      const SizedBox(width: 2),
      QuietButton(
        icon: 'folder',
        tooltip: HostWindow.revealLabel,
        onPressed: _found == null ? null : _reveal,
      ),
      const SizedBox(width: 4),
    ]);
  }
}

/// When an export was made: how long ago within the hour, then its date and time.
String exportAge(DateTime at, DateTime now) {
  final minutes = now.difference(at).inMinutes;
  if (minutes < 0 || minutes >= 60) return deskMoment(at);
  return minutes == 0 ? 'Just now' : '$minutes min ago';
}
