// The Export dialog: this photograph or all of them, or the photos chosen in the library
// (`files`), which need not be open; the format (or the original RAW), the size the
// engine can develop, quality, metadata and HDR, what the file will be, and Cancel that stops an
// export in flight. A movie offers its formats, sizes, HDR, frame rate, processing and file
// size instead. A photograph another app sent (round_trip.dart) starts on Export To that app,
// which needs no other choice; a file is still offered.
import 'package:flutter/widgets.dart';

import '../../model/editor.dart';
import '../../model/export.dart';
import '../kit/kit.dart';
import '../theme/theme.dart';
import 'dialogs.dart';
import 'video_controls.dart' show videoLabel;

void showExportDialog(BuildContext context, EditorModel editor, {List<PhotoFile>? files}) =>
    showModal(context, (close) => ExportDialog(editor: editor, onClose: close, files: files));

class ExportDialog extends StatefulWidget {
  const ExportDialog({super.key, required this.editor, required this.onClose, this.files});
  final EditorModel editor;
  final VoidCallback onClose;

  /// The photos to export in place of the strip's: the ones chosen in the library.
  final List<PhotoFile>? files;

  @override
  State<ExportDialog> createState() => _ExportDialogState();
}

class _ExportDialogState extends State<ExportDialog> {
  EditorModel get editor => widget.editor;
  ExportTool get exporter => editor.exporter;

  /// This Photo or All N Photos; each opening starts on the photo, or on the photos chosen in the
  /// strip when there are several.
  late String _scope = exporter.batchChosen ? 'all' : 'photo';

  /// Export To: the app that sent the photograph ('sender'), or a file.
  late String _destination = editor.roundTrips.of(editor.active) != null ? 'sender' : 'file';

  @override
  void initState() {
    super.initState();
    exporter.loadOptions();
  }

  /// The dialog closes once the export is under way in the background, or when it is saved
  /// where the editor waits for it.
  Future<void> _export(bool batch) async {
    if (_starting) return;
    setState(() => _starting = true);
    try {
      final saved = batch
          ? await exporter.exportAll(
              onStarted: _close, files: widget.files, cancelled: () => !mounted)
          : await exporter.exportPhoto(onStarted: _close);
      if (saved != null) _close();
    } finally {
      if (mounted) setState(() => _starting = false);
    }
  }

  /// An export was asked for and is not under way yet: its folder is being chosen, or photos
  /// that are not open are being read for their edits.
  bool _starting = false;

  /// The photograph, or every open one that was sent, goes back to its sender; each is saved
  /// in the background, so the dialog closes at once.
  void _exportBack(bool all) {
    if (all) {
      editor.roundTrips.saveAll();
    } else {
      editor.roundTrips.save().ignore();
    }
    _close();
  }

  void _close() {
    if (mounted) widget.onClose();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(listenable: editor, builder: _build);

  Widget _build(BuildContext context, Widget? _) {
    final files = widget.files;
    final doc = editor.active;
    if (files == null) {
      if (doc == null) return const SizedBox.shrink();
      if (doc.isMovie) return _buildMovie(context, doc);
    }
    final sent = files == null ? editor.roundTrips.of(doc) : null;
    if (sent != null && _destination == 'sender') return _buildBack(context, doc!, sent);
    final x = exporter;
    // Not under way yet (`_starting`), nothing may change, and Cancel still closes the dialog.
    final exporting = editor.exporting;
    final held = exporting || _starting;
    final count = files == null ? x.batchCount : x.filesCount(files);
    final batch = files != null || (count > 1 && _scope == 'all');
    final many = count != 1;
    final originalAvailable = !batch && x.originalAvailable(doc!);
    // A photograph with no camera RAW behind it has no original to export.
    if (x.type == originalType && !originalAvailable) x.type = x.types.first.$1;
    // DPX is one Cineon Log photograph's scan: not offered for a batch, or once the medium changes.
    final types = [for (final t in x.types) if (!batch || t.$1 != dpxType) t];
    if (x.type != originalType && !types.any((t) => t.$1 == x.type)) x.type = types.first.$1;
    final dpx = x.type == dpxType;
    final original = x.type == originalType;
    final sizes = x.sizes(batch: batch);
    final unavailable = x.unavailable(batch: batch);
    // The largest size it can develop stands in for one it cannot, as the Mac app selects.
    final sizeId = x.sizeId(batch: batch);
    if (x.size != sizeId) x.size = sizeId;
    final warning = resolutionLimitWarning(sizes, sizeId, unavailable);
    final hdrOffered = batch ? x.batchHDR : (x.options?.hdr == true || x.type == exrType);
    final isHdrFormat = hdrStillTypes.contains(x.type);
    final isExr = x.type == exrType;
    final hdr = isHdrFormat && hdrOffered && x.effectivePhotoHDR(batch: batch);
    final showHdrTransfer = hdr && hdrTransferStillTypes.contains(x.type);
    final showColorSpace = !hdr &&
        !isExr &&
        !dpx &&
        x.colorSpaces.isNotEmpty &&
        (batch || x.options?.dpx != true);
    final showLinearGamut = isExr || (hdr && x.type == 'image/tiff');
    // The last settings kept are a movie's while one is shown.
    final last = files != null && doc?.isMovie == true ? null : x.last;
    // Every policy is offered for photos that are not open: the engine asks nothing of them.
    final metadata = files != null ? metadataLabels.keys.toList() : x.options?.metadata;
    final palette = Palette.of(context);

    return DialogCard(
      title: batch && many ? 'Export $count photos' : 'Export image',
      width: 480,
      actions: [
        PillButton('Cancel', onPressed: exporting ? x.cancel : widget.onClose),
        PillButton(
          exporting
              ? 'Exporting…'
              : original
                  ? 'Export Original'
                  : batch && many
                      ? 'Export $count Photos'
                      : 'Export',
          variant: ButtonVariant.accent,
          // Photos chosen in the library can all turn out to be movies, which leaves nothing to
          // write. The shown photograph is always there to export, also where the engine has
          // no Export All and so counts none.
          onPressed:
              held || (files != null && count == 0) || (!original && unavailable.contains(sizeId))
                  ? null
                  : () => _export(batch),
        ),
      ],
      children: [
        // The fieldset: nothing changes while an export runs.
        IgnorePointer(
          ignoring: held,
          child: Opacity(
            opacity: held ? .45 : 1,
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              if (sent != null) _destinationRow(sent),
              if (count > 1 && files == null)
                _SelectRow('Export', PickerField<String>(
                  value: _scope,
                  options: [
                    const PickerOption('photo', 'This Photo'),
                    PickerOption('all', x.batchChosen ? '$count Chosen Photos' : 'All $count Photos'),
                  ],
                  onChanged: (v) => setState(() => _scope = v),
                )),
              if (last != null && !_same(last, x.current))
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  // In a row, so the button keeps its own width.
                  child: Row(children: [
                    PillButton('Use Last Export Settings', onPressed: x.applyLast),
                  ]),
                ),
              _SelectRow('Format', PickerField<String>(
                value: x.type,
                options: [
                  for (final (id, label) in types) PickerOption(id, label),
                  if (originalAvailable) const PickerOption(originalType, 'Original RAW'),
                ],
                onChanged: (v) => setState(() => x.type = v),
              )),
              if (original)
                const _Detail('Copies the original camera RAW file. Fotufilm edits and the '
                    'resolution setting are not included.')
              else ...[
                _SelectRow('Size', PickerField<String>(
                  value: sizeId,
                  options: [
                    for (final s in sizes)
                      PickerOption(
                        s.id,
                        [s.label, ?s.detail, if (unavailable.contains(s.id)) 'Exceeds safe memory limit']
                            .join(' · '),
                        enabled: !unavailable.contains(s.id),
                      ),
                  ],
                  onChanged: (v) => setState(() => x.size = v),
                )),
                if (warning != null) _Detail(warning),
                if (lossyTypes.contains(x.type))
                  Padding(
                    padding: const EdgeInsets.only(top: 10, bottom: 4),
                    child: AdjustmentRow(
                      label: 'Quality',
                      value: x.quality.toDouble(),
                      range: const SliderRange(min: 1, max: 100, step: 1, def: 95),
                      onChanged: (v) => setState(() => x.quality = v.round()),
                    ),
                  ),
                if (metadata != null && !dpx)
                  _SelectRow('Metadata', PickerField<String>(
                    value: x.metadata,
                    options: [
                      for (final id in metadata) PickerOption(id, metadataLabels[id] ?? id),
                    ],
                    onChanged: (v) => setState(() => x.metadata = v),
                  )),
                if (isHdrFormat && hdrOffered && !isExr)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: SwitchRow(
                      label: 'HDR',
                      value: x.effectivePhotoHDR(batch: batch),
                      onChanged: (v) => x.hdr = v,
                    ),
                  ),
                if (showHdrTransfer)
                  _SelectRow('HDR Transfer', PickerField<String>(
                    value: x.photoHDRTransfer,
                    options: const [
                      PickerOption('pq', 'PQ (HDR10 · BT.2100)'),
                      PickerOption('hlg', 'HLG (BT.2100)'),
                    ],
                    onChanged: (v) => x.photoHDRTransfer = v,
                  )),
                if (showColorSpace) _colorSpaceRow(x.type),
                if (isExr)
                  _SelectRow('Bit Depth', PickerField<int>(
                    value: x.exrDepth,
                    options: const [
                      PickerOption(16, '16-bit Half Float'),
                      PickerOption(32, '32-bit Float'),
                    ],
                    onChanged: (v) => x.exrDepth = v,
                  )),
                if (showLinearGamut)
                  _SelectRow('Linear Gamut', PickerField<String>(
                    value: x.hdrGamut,
                    options: const [
                      PickerOption('rec2020', 'Rec.2020 Linear'),
                      PickerOption('display-p3', 'Display P3 Linear'),
                    ],
                    onChanged: (v) => x.hdrGamut = v,
                  )),
                _Detail('${batch ? (many ? '$count photos' : '1 photo') : _pixels(x.delivered(doc!))} · '
                    '${_stillSpecLabel(x.type, dpx: dpx, hdr: hdr, transfer: x.photoHDRTransfer, exrDepth: x.exrDepth, gamut: x.hdrGamut, colorSpace: showColorSpace ? x.colorSpaceLabel(x.type) : 'Display P3')}'),
                if (dpx)
                  const _Detail('Printing density for grading. In DaVinci Resolve, read it as '
                      'Cineon Film Log.'),
                _Detail(!batch
                    ? 'Exports the finished image with the current crop and adjustments.'
                    : many
                        ? 'Exports every photo with its own film, crop and adjustments into one '
                            'folder.'
                        : 'Exports the photo with its film, crop and adjustments into a folder.'),
              ],
            ]),
          ),
        ),
        if (exporting || (_starting && editor.status != null))
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Text(editor.status ?? 'Preparing export',
                style: editorText(context, color: palette.text)),
          ),
      ],
    );
  }

  static String _pixels(PixelSize size) => '${size.width} × ${size.height} pixels';

  static String _stillSpecLabel(
    String type, {
    required bool dpx,
    required bool hdr,
    required String transfer,
    required int exrDepth,
    required String gamut,
    required String colorSpace,
  }) {
    if (dpx) return 'Cineon log · 10-bit';
    final gamutName = gamut == 'rec2020' ? 'Rec.2020' : 'Display P3';
    final trName = transfer == 'pq' ? 'PQ (HDR10)' : 'HLG';
    if (type == exrType) return '$gamutName Linear · $exrDepth-bit Float · HDR';
    if (!hdr) {
      return '$colorSpace · ${deepStillTypes.contains(type) ? '16-bit' : '8-bit'}';
    }
    return switch (type) {
      'image/heic' => 'Display P3 · ISO 21496-1 Gain Map · HDR',
      'image/jpeg' => 'Display P3 · Ultra HDR / ISO 21496-1 Gain Map',
      'image/png' => 'BT.2020 · 16-bit $trName (cICP)',
      'image/avif' => 'BT.2020 · 10-bit $trName · AVIF',
      'image/jxl' => 'BT.2020 · $trName · JPEG XL',
      'image/tiff' => '$gamutName Linear · 32-bit Float · HDR',
      _ => 'Display P3 · HDR',
    };
  }

  /// Color Space for a file of `type`: the Print panel's choice.
  Widget _colorSpaceRow(String type) => _SelectRow('Color Space', PickerField<String>(
        value: exporter.colorSpaceFor(type),
        options: [for (final s in exporter.colorSpacesFor(type)) PickerOption(s.id, s.label)],
        onChanged: (v) => exporter.colorSpace = v,
      ));

  /// Export To, for a photograph another app sent: that app, or a file.
  Widget _destinationRow(RoundTripPhoto sent) => _SelectRow('Export To', PickerField<String>(
        value: _destination,
        options: [PickerOption('sender', sent.sender), const PickerOption('file', 'File')],
        onChanged: (v) => setState(() => _destination = v),
      ));

  /// A photograph going back to the app that sent it: there is nothing to choose but how many.
  Widget _buildBack(BuildContext context, PhotoDocument doc, RoundTripPhoto sent) {
    final count = editor.roundTrips.open.length;
    final all = count > 1 && _scope == 'all';
    final size = exporter.cropSize(doc);
    return DialogCard(
      title: all ? 'Export $count photos' : 'Export image',
      width: 480,
      actions: [
        PillButton('Cancel', onPressed: widget.onClose),
        PillButton(
          all ? 'Export $count Photos' : 'Export',
          variant: ButtonVariant.accent,
          onPressed: editor.exporting ? null : () => _exportBack(all),
        ),
      ],
      children: [
        _destinationRow(sent),
        if (count > 1)
          _SelectRow('Export', PickerField<String>(
            value: all ? 'all' : 'photo',
            options: [
              const PickerOption('photo', 'This Photo'),
              PickerOption('all', 'All $count Photos from ${sent.sender}'),
            ],
            onChanged: (v) => setState(() => _scope = v),
          )),
        _Detail('${all ? '$count photos' : '${size.width} × ${size.height} pixels'} · '
            '${exporter.colorSpaceLabel('image/tiff')} · 16-bit TIFF'),
        if (exporter.colorSpaces.isNotEmpty) _colorSpaceRow('image/tiff'),
        _Detail('Exports ${all ? 'each finished image' : 'the finished image'} at full size '
            'beside its original, with the current crop and adjustments. ${sent.sender} adds '
            'it to the catalogue, stacked with the original.'),
      ],
    );
  }

  /// A movie's export.
  Widget _buildMovie(BuildContext context, PhotoDocument doc) {
    final x = exporter;
    final exporting = editor.exporting;
    final palette = Palette.of(context);
    final type = x.videoType;
    final sizes = x.sizes(batch: false);
    final sizeId = x.sizeId(batch: false);
    if (x.size != sizeId) x.size = sizeId;
    final last = x.last;
    final delivered = x.delivered(doc);
    final hdr = type?['hdr'] == true;
    final rates = x.videoFrameRates;
    String label(String key) => videoLabel(editor, key);
    return DialogCard(
      title: label('export'),
      width: 480,
      actions: [
        PillButton('Cancel', onPressed: exporting ? x.cancel : widget.onClose),
        PillButton(
          exporting ? 'Exporting…' : 'Export',
          variant: ButtonVariant.accent,
          onPressed: exporting || type == null ? null : () => _export(false),
        ),
      ],
      children: [
        IgnorePointer(
          ignoring: exporting,
          child: Opacity(
            opacity: exporting ? .45 : 1,
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              if (last != null && !_same(last, x.current))
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(children: [
                    PillButton('Use Last Export Settings', onPressed: x.applyLast),
                  ]),
                ),
              _SelectRow('Format', PickerField<String>(
                value: type?['id'] as String? ?? x.videoFormat,
                options: [
                  for (final t in x.videoTypes)
                    PickerOption(t['id'] as String, t['label'] as String),
                ],
                onChanged: (v) => setState(() => x.videoFormat = v),
              )),
              _SelectRow('Size', PickerField<String>(
                value: sizeId,
                options: [
                  for (final s in sizes) PickerOption(s.id, [s.label, ?s.detail].join(' · ')),
                ],
                onChanged: (v) => setState(() => x.size = v),
              )),
              if (hdr) ...[
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: SwitchRow(
                      label: 'HDR',
                      value: x.effectiveVideoHDR,
                      onChanged: (v) => x.videoHDR = v),
                ),
                if (x.effectiveVideoHDR)
                  _SelectRow('HDR Transfer', PickerField<String>(
                    value: x.videoHDRTransfer,
                    options: const [
                      PickerOption('pq', 'PQ (HDR10 · BT.2100)'),
                      PickerOption('hlg', 'HLG (BT.2100)'),
                    ],
                    onChanged: (v) => x.videoHDRTransfer = v,
                  )),
              ],
              if (rates.isNotEmpty)
                _SelectRow(label('frameRate'), PickerField<int?>(
                  value: x.videoFrameRate,
                  options: [
                    PickerOption(null, label('frameRateSource')),
                    for (final rate in rates) PickerOption(rate, '$rate fps'),
                  ],
                  onChanged: (v) => x.videoFrameRate = v,
                )),
              if (x.videoProcessingOffered)
                _SelectRow('Processing', PickerField<String>(
                  value: x.videoProcessing,
                  options: const [PickerOption('full', 'Full'), PickerOption('fast', 'Fast')],
                  onChanged: (v) => x.videoProcessing = v,
                )),
              if (type?['quality'] != false && x.videoBitrates.isNotEmpty)
                _SelectRow('File Size', PickerField<String>(
                  value: x.videoBitrate,
                  options: [
                    for (final b in x.videoBitrates)
                      PickerOption(b['id'] as String, b['label'] as String),
                  ],
                  onChanged: (v) => x.videoBitrate = v,
                )),
              _Detail('${delivered.width} × ${delivered.height} pixels · '
                  '${hdr && x.effectiveVideoHDR ? 'BT.2020' : (type?['colorSpace'] == 'display-p3' ? 'Display P3' : 'sRGB')} · '
                  '${type?['bits'] ?? 8}-bit${hdr && x.effectiveVideoHDR ? (x.videoHDRTransfer == 'pq' ? ' PQ (HDR10)' : ' HLG') : ''}'),
              const _Detail('Exports every frame in the trim range with the current film, crop, '
                  'and adjustments. Writes directly to disk; no upload. Odd dimensions are '
                  'padded by one pixel.'),
            ]),
          ),
        ),
        if (exporting)
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Text(editor.status ?? 'Preparing export',
                style: editorText(context, color: palette.text)),
          ),
      ],
    );
  }

  /// The last settings equal the dialog's.
  static bool _same(Json a, Json b) =>
      a.length == b.length && a.entries.every((e) => b[e.key] == e.value);
}

/// A name on the left and its picker on the right (`[role=dialog] .select-row`); in a narrow
/// dialog the picker gives way so the name keeps a line of its own.
class _SelectRow extends StatelessWidget {
  const _SelectRow(this.label, this.control);
  final String label;
  final Widget control;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: LayoutBuilder(
          builder: (context, constraints) => Row(children: [
            Expanded(child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis)),
            const SizedBox(width: 12),
            SizedBox(
                width: (constraints.maxWidth - 96).clamp(120, 260).toDouble(), child: control),
          ]),
        ),
      );
}

/// A muted line under the controls (`.export-detail`).
class _Detail extends StatelessWidget {
  const _Detail(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 10),
        child: Text(text,
            style: editorText(context,
                size: TextSizes.label, color: Palette.of(context).muted, height: 1.6)),
      );
}
