// The transport's video settings: the trim, the export cadence the native exporter retimes to, and
// whether the sound goes with an export. They are the edit's (`edit.video`), so they undo and are
// kept with it. How the movie's codes are read is on the transport itself (video_controls.dart), or on
// a phone first in this panel with how the movie plays, opened from the top bar's video button.
import 'package:flutter/widgets.dart';

import '../../model/editor.dart';
import '../kit/kit.dart';
import '../theme/theme.dart';
import 'video_controls.dart' show videoLabel;

/// The speeds a movie plays at, and how one is written: 0.25×, 1×.
const videoSpeeds = [0.25, 0.5, 1.0, 1.5, 2.0];
String speedLabel(double rate) =>
    '${rate == rate.roundToDouble() ? '${rate.round()}' : '$rate'}×';

class VideoSettingsButton extends StatelessWidget {
  const VideoSettingsButton({super.key, required this.editor});
  final EditorModel editor;

  @override
  Widget build(BuildContext context) => Builder(
        builder: (anchor) => QuietButton(
          key: const ValueKey('video-settings'),
          icon: 'adjustments',
          tooltip: videoLabel(editor, 'settings'),
          size: Metrics.videoButton,
          iconSize: Metrics.videoIcon,
          opensMenu: true,
          onPressed: editor.video.disabled ? null : () => showVideoSettings(anchor, editor),
        ),
      );
}

/// Opens the settings over `anchor`; under it, with how the movie plays, for a phone's top bar.
AnchoredOverlay showVideoSettings(BuildContext anchor, EditorModel editor, {bool phone = false}) =>
    showAnchored(
      anchor,
      (context, close) => PopoverSurface(
        child: ListenableBuilder(
          listenable: Listenable.merge([editor, editor.video]),
          builder: (context, _) => phone
              ? SingleChildScrollView(child: VideoSettingsPanel(editor: editor, plays: true))
              : VideoSettingsPanel(editor: editor),
        ),
      ),
      alignEnd: true,
      above: !phone,
      width: Metrics.videoSettingsWidth,
    );

class VideoSettingsPanel extends StatelessWidget {
  const VideoSettingsPanel({super.key, required this.editor, this.plays = false});
  final EditorModel editor;

  /// How the movie plays comes first: a phone's transport leaves it to this panel.
  final bool plays;

  List<Widget> _playing(BuildContext context, VideoClip clip) {
    final video = editor.video;
    final enabled = !video.disabled;
    final doc = editor.active!;
    String label(String key) => videoLabel(editor, key);
    return [
      Text(clipSummary(doc.width, doc.height, clip),
          style: editorText(context, color: Palette.of(context).muted)),
      Row(crossAxisAlignment: CrossAxisAlignment.start, spacing: 8, children: [
        Expanded(
          child: PickerField<double>(
            key: const ValueKey('video-speed'),
            label: label('speed'),
            value: video.rate,
            enabled: enabled,
            options: [for (final speed in videoSpeeds) PickerOption(speed, speedLabel(speed))],
            onChanged: video.setRate,
          ),
        ),
        Expanded(
          child: PickerField<String>(
            key: const ValueKey('video-quality'),
            label: 'Playback quality',
            detail: playbackQualityHelp,
            value: video.quality,
            enabled: enabled,
            options: [for (final (id, name, _) in playbackQualities) PickerOption(id, name)],
            onChanged: (id) => video.quality = id,
          ),
        ),
      ]),
      PickerField<String>(
        key: const ValueKey('video-color'),
        label: label('encoding'),
        value: video.settings['encoding'] as String? ?? 'standard',
        enabled: enabled,
        options: [
          for (final (id, name) in videoEncodings)
            PickerOption(id, id == 'standard' ? videoColorLabel(id, clip) : name),
        ],
        onChanged: (id) => video.changeSettings({'encoding': id}),
      ),
      SwitchRow(
          label: label('loop'), value: video.loop, enabled: enabled, onChanged: video.setLoop),
      if (clip.audio)
        SwitchRow(
            label: label('mute'), value: video.muted, enabled: enabled, onChanged: video.setMuted),
      ColoredBox(color: Palette.of(context).border, child: const SizedBox(height: 1)),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final video = editor.video;
    final clip = video.clip;
    if (clip == null) return const SizedBox.shrink();
    String label(String key) => videoLabel(editor, key);
    final settings = video.settings;
    final (:start, :end) = video.range;
    final position = video.position;
    final enabled = !video.disabled;
    void setStart(double value) {
      if (value.isFinite && value >= clip.start && value < end) {
        video.changeSettings({'trimStart': value});
      }
    }

    void setEnd(double value) {
      if (value.isFinite && value > start && value <= clip.duration) {
        video.changeSettings({'trimEnd': value});
      }
    }

    // Retiming is the native exporter's; an engine without it keeps the source's rate.
    final cadence = (editor.engine?.capabilities['videoFrameRates'] as List?)?.isNotEmpty == true;
    final frameRate = (settings['frameRate'] as num?)?.toInt();
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        spacing: 14,
        children: [
          Text(label('settings'),
              style: editorText(context, size: TextSizes.heading, weight: FontWeight.w600)),
          if (plays) ..._playing(context, clip),
          Column(spacing: 6, children: [
            Row(spacing: 8, children: [
              Expanded(
                child: _SecondsField(
                    label: label('trimStart'), value: start, enabled: enabled, onSubmitted: setStart),
              ),
              Expanded(
                child: _SecondsField(
                    label: label('trimEnd'), value: end, enabled: enabled, onSubmitted: setEnd),
              ),
            ]),
            Row(spacing: 8, children: [
              Expanded(
                child: QuietButton(
                    label: label('setIn'),
                    onPressed: enabled && position < end ? () => setStart(position) : null),
              ),
              Expanded(
                child: QuietButton(
                    label: label('setOut'),
                    onPressed: enabled && position > start ? () => setEnd(position) : null),
              ),
            ]),
          ]),
          Align(
            alignment: Alignment.centerLeft,
            child: QuietButton(
              label: label('resetTrim'),
              onPressed: enabled && (start != clip.start || end != clip.duration)
                  ? () => video.changeSettings({'trimStart': clip.start, 'trimEnd': null})
                  : null,
            ),
          ),
          if (cadence) ...[
            PickerField<int?>(
              label: label('cadence'),
              value: frameRate,
              enabled: enabled,
              options: [for (final (rate, key) in videoCadences) PickerOption(rate, label(key))],
              onChanged: (rate) => video.changeSettings({'frameRate': rate}),
            ),
            Transform.translate(
              offset: const Offset(0, -8),
              child: Text(label('cadenceNote'),
                  style: editorText(context, color: Palette.of(context).muted)),
            ),
          ],
          SwitchRow(
            label: label('audio'),
            value: settings['audio'] != false,
            enabled: enabled,
            onChanged: (audio) => video.changeSettings({'audio': audio}),
          ),
        ],
      ),
    );
  }
}

/// A number of seconds to three places, labelled above, committed on Enter or leaving it.
class _SecondsField extends StatefulWidget {
  const _SecondsField(
      {required this.label, required this.value, required this.enabled, required this.onSubmitted});
  final String label;
  final double value;
  final bool enabled;
  final ValueChanged<double> onSubmitted;

  @override
  State<_SecondsField> createState() => _SecondsFieldState();
}

class _SecondsFieldState extends State<_SecondsField> {
  late final _controller = TextEditingController(text: _format(widget.value));
  final _focus = FocusNode();

  static String _format(double value) => formatNumber(value, decimals: 3);

  @override
  void initState() {
    super.initState();
    _focus.addListener(() {
      if (!_focus.hasFocus) _commit();
    });
  }

  @override
  void didUpdateWidget(_SecondsField old) {
    super.didUpdateWidget(old);
    if (!_focus.hasFocus) _controller.text = _format(widget.value);
  }

  void _commit() {
    final parsed = double.tryParse(_controller.text.replaceAll(',', '').trim());
    if (parsed != null && parsed.isFinite && parsed != widget.value) widget.onSubmitted(parsed);
    // A value the trim refuses goes back to the one it has.
    if (mounted) _controller.text = _format(widget.value);
  }

  @override
  void dispose() {
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Opacity(
        opacity: widget.enabled ? 1 : .45,
        child: IgnorePointer(
          ignoring: !widget.enabled,
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            FieldLabel(widget.label),
            const SizedBox(height: 3),
            Container(
              height: Metrics.control,
              padding: const EdgeInsets.symmetric(horizontal: 7),
              alignment: Alignment.centerLeft,
              decoration: BoxDecoration(
                  color: Palette.of(context).gray100,
                  borderRadius: BorderRadius.circular(Metrics.radius)),
              child: EditableField(
                controller: _controller,
                focusNode: _focus,
                style: editorText(context),
                onSubmitted: (_) => _commit(),
              ),
            ),
          ]),
        ),
      );
}
