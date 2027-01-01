// The picked photo's information at the right of the desk: the photo itself, its name and folder,
// how it was taken, and the facts of its file. Several picked are told together.
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../model/desk.dart';
import '../../../model/editor.dart';
import '../../../model/library_model.dart';
import '../../../model/photo_info.dart';
import '../../kit/kit.dart';
import '../../theme/theme.dart';
import 'desk_pictures.dart';
import 'desk_print.dart';

class PhotoInfoPanel extends StatefulWidget {
  const PhotoInfoPanel(
      {super.key, required this.library, required this.photos, required this.onClose});
  final PhotoLibrary library;

  /// The picked photos, at least one.
  final List<LibraryPhoto> photos;
  final VoidCallback onClose;

  static const width = 264.0;

  @override
  State<PhotoInfoPanel> createState() => _PhotoInfoPanelState();
}

class _PhotoInfoPanelState extends State<PhotoInfoPanel> {
  late final _pictures = DeskPictures(widget.library);
  final _scroll = ScrollController();
  static const _margin = 16.0;

  /// The photo on show and what its file says.
  LibraryPhoto? _photo;
  PhotoInfo? _info;
  Timer? _late;

  @override
  void initState() {
    super.initState();
    _turnTo(widget.photos);
  }

  @override
  void didUpdateWidget(PhotoInfoPanel old) {
    super.didUpdateWidget(old);
    _turnTo(widget.photos);
  }

  @override
  void dispose() {
    _late?.cancel();
    _pictures.dispose();
    _scroll.dispose();
    super.dispose();
  }

  LibraryPhoto? _next;

  /// The photo before it stays until the next one's file was read, which takes a moment, so the
  /// panel changes at once.
  void _turnTo(List<LibraryPhoto> photos) {
    final photo = photos.length == 1 ? photos.single : null;
    if (identical(photo, _next)) return;
    _next = photo;
    _late?.cancel();
    if (photo == null) {
      _photo = _info = null;
      return;
    }
    void show(PhotoInfo? info) {
      _late?.cancel();
      if (!mounted || !identical(photo, _next)) return;
      setState(() {
        _photo = photo;
        _info = info;
      });
      _pictures.want([(photo, 480)]);
    }

    if (_photo == null) {
      _photo = photo;
      _pictures.want([(photo, 480)]);
    } else {
      _late = Timer(const Duration(milliseconds: 150), () => show(null));
    }
    widget.library.infoOf(photo).then(show);
  }

  @override
  Widget build(BuildContext context) {
    final colors = DeskColors.of(context), photo = _photo;
    return Container(
      color: colors.side,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Container(
          height: 36,
          alignment: Alignment.centerRight,
          padding: const EdgeInsets.only(right: 8),
          child: QuietButton(
              icon: 'close', tooltip: 'Hide Information', color: colors.faint, onPressed: widget.onClose),
        ),
        Expanded(
          child: ThinScroll(
            controller: _scroll,
            child: SingleChildScrollView(
              controller: _scroll,
              padding: const EdgeInsets.fromLTRB(_margin, 0, _margin, 24),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: photo == null ? _several(colors) : _one(colors, photo),
              ),
            ),
          ),
        ),
      ]),
    );
  }

  Widget _title(DeskColors colors, String title, String below) =>
      Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 3, children: [
        Text(title,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: editorText(context,
                size: TextSizes.heading, weight: FontWeight.w700, color: colors.ink)),
        Text(below, style: editorText(context, color: colors.faint)),
      ]);

  Widget _facts(DeskColors colors, List<(String, String)> facts) =>
      Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 11, children: [
        for (final (name, value) in facts)
          MergeSemantics(
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 1, children: [
              Text(name, style: editorText(context, size: TextSizes.label, color: colors.faint)),
              Text(value, style: editorText(context, size: TextSizes.section, color: colors.ink)),
            ]),
          ),
      ]);

  List<Widget> _one(DeskColors colors, LibraryPhoto photo) {
    final folder = widget.library.folderById(photo.folderId);
    final capture = _info?.capture, exposure = capture?.exposure ?? const <String>[];
    return [
      Center(
        child: DeskPrint(photo, _pictures,
            within: const Size(PhotoInfoPanel.width - 2 * _margin, 210), border: 7),
      ),
      const SizedBox(height: 18),
      _title(colors, photo.name,
          [?folder?.name, if (photo.directory.isNotEmpty) ...photo.directory.split('/')].join(' › ')),
      const SizedBox(height: 16),
      if (capture != null) ...[
        Container(
          padding: const EdgeInsets.all(12),
          decoration:
              BoxDecoration(color: colors.bar, borderRadius: BorderRadius.circular(10)),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: 3, children: [
            if (capture.camera case final camera?)
              Text(camera,
                  style: editorText(context,
                      size: TextSizes.section, weight: FontWeight.w700, color: colors.ink)),
            if (capture.lens case final lens?)
              Text(lens, style: editorText(context, color: colors.faint)),
            if (exposure.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 5),
                child: Wrap(spacing: 11, runSpacing: 4, children: [
                  for (final value in exposure)
                    Text(value,
                        style: editorText(context, weight: FontWeight.w600, color: colors.ink)),
                ]),
              ),
          ]),
        ),
        const SizedBox(height: 16),
      ],
      _facts(colors, photoFacts(photo, _info)),
    ];
  }

  List<Widget> _several(DeskColors colors) {
    final photos = widget.photos;
    return [
      _title(colors, photoCount(photos.length), deskDates(photos)),
      const SizedBox(height: 16),
      _facts(colors, [('File Size', fileSize(photos.fold(0, (sum, p) => sum + p.size)))]),
    ];
  }
}
