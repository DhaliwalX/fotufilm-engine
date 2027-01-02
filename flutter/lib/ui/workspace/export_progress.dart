// Exports running in the background, in the title bar: a ring beside Export that fills as the
// running export goes, and a click on it opens what it is doing, the exports waiting after it and
// Cancel for each.
import 'package:flutter/widgets.dart';

import '../../model/editor.dart';
import '../../model/export.dart' show ExportJob;
import '../kit/kit.dart';
import '../theme/theme.dart';

class ExportProgressButton extends StatefulWidget {
  const ExportProgressButton({super.key, required this.editor, this.size = Metrics.control});
  final EditorModel editor;
  final double size;

  @override
  State<ExportProgressButton> createState() => _ExportProgressButtonState();
}

class _ExportProgressButtonState extends State<ExportProgressButton> with PointerTint {
  @override
  Widget build(BuildContext context) {
    final jobs = widget.editor.exporter.jobs;
    final job = jobs.firstOrNull;
    if (job == null) return const SizedBox.shrink();
    final palette = Palette.of(context);
    final waiting = jobs.length - 1;
    return HoverTip(
      message: '${job.step ?? job.detail ?? 'Exporting ${job.title}'}${waiting > 0 ? ' · $waiting more waiting' : ''}',
      child: PressTrigger(
        onPress: () => showAnchored(context, (_, close) => _ExportPanel(widget.editor, close),
            alignEnd: true, width: 300),
        child: tinted(
          child: Container(
            width: widget.size,
            height: widget.size,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: hovered ? palette.hover : null,
              borderRadius: BorderRadius.circular(Metrics.radius),
            ),
            child: ProgressRing(value: job.progress, size: 16),
          ),
        ),
      ),
    );
  }
}

/// What the ring opens: the running export and the ones waiting, each with Cancel. It closes
/// when the last is done.
class _ExportPanel extends StatelessWidget {
  const _ExportPanel(this.editor, this.close);
  final EditorModel editor;
  final VoidCallback close;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: editor,
        builder: (context, _) {
          final jobs = editor.exporter.jobs;
          if (jobs.isEmpty) {
            WidgetsBinding.instance.addPostFrameCallback((_) => close());
            return const SizedBox.shrink();
          }
          return PopoverSurface(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (final (index, job) in jobs.indexed) ...[
                    if (index > 0) const SizedBox(height: 10),
                    _JobRow(editor, job),
                  ],
                ],
              ),
            ),
          );
        },
      );
}

class _JobRow extends StatelessWidget {
  const _JobRow(this.editor, this.job);
  final EditorModel editor;
  final ExportJob job;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    return Row(children: [
      Expanded(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(job.running ? job.detail ?? 'Exporting ${job.title}' : job.title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: editorText(context, color: palette.text)),
          const SizedBox(height: 6),
          if (job.running) ProgressBar(value: job.progress),
          if (!job.running || job.step != null) ...[
            if (job.running) const SizedBox(height: 6),
            Text(job.running ? job.step! : 'Waiting',
                style: editorText(context, size: TextSizes.caption, color: palette.muted)),
          ],
        ]),
      ),
      const SizedBox(width: 12),
      QuietButton(
        icon: 'close',
        tooltip: job.running ? 'Cancel export' : 'Remove from queue',
        iconSize: 14,
        onPressed: () => editor.exporter.cancelJob(job),
      ),
    ]);
  }
}
