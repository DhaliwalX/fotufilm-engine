// The Mac app's Settings window: what new photographs start on, how photos export, and the film
// model. Everything here is kept on this device; open photographs keep their own edits. Video's
// settings wait for video in this editor. A phone has it as a page over the whole screen.
import 'package:file_selector/file_selector.dart';
import 'package:flutter/widgets.dart';

import '../../model/app_dialogs.dart';
import '../../model/editor.dart';
import '../../model/film_packs.dart';
import '../../model/film_suggestion.dart';
import '../../model/new_photo.dart';
import '../kit/kit.dart';
import '../phone/phone_editor.dart' show PhoneButton;
import '../theme/theme.dart';
import 'app_dialogs.dart';

enum SettingsPane { general, output, filmModel }

class SettingsDialog extends StatefulWidget {
  const SettingsDialog(
      {super.key, required this.editor, required this.onClose, this.page = false});
  final EditorModel editor;
  final VoidCallback onClose;

  /// Fills a phone's screen instead of a card.
  final bool page;

  /// The pane a driver or a later opening asks for.
  static SettingsPane pane = SettingsPane.general;

  @override
  State<SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<SettingsDialog> {
  late SettingsPane _pane = SettingsDialog.pane;

  @override
  Widget build(BuildContext context) {
    final editor = widget.editor;
    return ListenableBuilder(
      listenable: Listenable.merge(
          [editor, editor.settings, editor.filmPacks, editor.filmSuggestion]),
      builder: (context, _) {
        final tabs = SegmentedControl<SettingsPane>(
          items: const [
            (SettingsPane.general, 'General'),
            (SettingsPane.output, 'Output'),
            (SettingsPane.filmModel, 'Film Model'),
          ],
          selected: _pane,
          onChanged: (p) => setState(() => _pane = SettingsDialog.pane = p),
        );
        final pane = switch (_pane) {
          SettingsPane.general => _general(context),
          SettingsPane.output => _output(),
          SettingsPane.filmModel => _filmModel(),
        };
        if (widget.page) return _Page(tabs: tabs, pane: _pane, onBack: widget.onClose, children: pane);
        return AppDialogCard(
          title: 'Settings',
          onDismiss: widget.onClose,
          children: [tabs, const SizedBox(height: 8), ...pane],
        );
      },
    );
  }

  AppSettings get _settings => widget.editor.settings;

  List<PickerOption<String?>> _choices(String field) => [
        for (final c in (widget.editor.catalogue.control(field)['choices'] as List).cast<Json>())
          PickerOption(c['id'] as String, c['label'] as String),
      ];

  // ── General ─────────────────────────────────────────────────────────────────────────────

  List<Widget> _general(BuildContext context) {
    final editor = widget.editor;
    final suggestion = editor.filmSuggestion;
    final learned = suggestion.learned == null || suggestion.learned! > 0;
    final engines = editor.renderEngines;
    return [
      if (engines.length > 1) ...[
        const PaneHeading('Render Engine'),
        _SettingPicker(
          label: 'Engine',
          setting: 'renderEngine',
          settings: _settings,
          options: [
            for (final e in engines)
              PickerOption(e['id'] as String, e['label'] as String),
          ],
          onSet: (id) {
            if (id != null) editor.setRenderEngine(id).ignore();
          },
        ),
        PaneNote(
          '${editor.backendName != null ? 'Active backend: ${editor.backendName}. ' : ''}'
          'Runs strictly on the selected engine with no automatic fallback when Vogel is active.',
        ),
      ],
      const PaneHeading('New Photos'),
      _SettingPicker(
        label: 'Starting Film',
        setting: 'startingFilm',
        settings: _settings,
        options: [
          const PickerOption(null, 'Current Film'),
          const PickerOption('none', 'Normal'),
          for (final s in editor.stocks) PickerOption(s['id'] as String, s['name'] as String),
        ],
      ),
      _SettingPicker(
        label: 'Film Format',
        setting: 'startingFormat',
        settings: _settings,
        options: [
          const PickerOption(null, 'Match the Film'),
          for (final f in editor.catalogue.filmFormats)
            PickerOption(f['id'] as String, f['name'] as String),
        ],
      ),
      _SettingPicker(
        label: 'Start New Photos in HDR',
        setting: 'startingHDR',
        settings: _settings,
        options: const [
          PickerOption('off', 'Off'),
          PickerOption('hdrSourcesAndSlides', 'HDR Sources & Slides'),
          PickerOption('always', 'Always'),
        ],
      ),
      const PaneNote('Automatically enables Print → HDR Output when opening new photographs. '
          'Existing edits are never changed.'),
      if (suggestion.available) ...[
        _SettingSwitch(label: 'Suggest a Film Automatically', setting: 'autoFilm', settings: _settings),
        const PaneNote('Suggests a film when you open a photo, based on your previous choices. '
            'You can select a different film at any time.'),
        const SizedBox(height: 6),
        Align(
          alignment: Alignment.centerLeft,
          child: _ForgetButton(suggestion: suggestion, learned: learned),
        ),
      ],
      if (editor.filmPacks.available) _FilmPacksSection(packs: editor.filmPacks),
      if (editor.updates.available) ...[
        const PaneHeading('Updates'),
        _SettingSwitch(
            label: 'Check for Updates Automatically',
            setting: 'updateChecksAutomatically',
            settings: _settings),
        _SettingSwitch(label: 'Include Pre-releases', setting: 'updatePrereleases', settings: _settings),
      ],
      // A phone's gallery has no menu to open it from.
      if (widget.page) ...[
        const PaneHeading('About'),
        const SizedBox(height: 6),
        Align(
          alignment: Alignment.centerLeft,
          child: PillButton('What’s New',
              onPressed: () => editor.dialogs.request(AppDialog.whatsNew)),
        ),
      ],
      const PaneHeading('Reset'),
      const SizedBox(height: 6),
      Align(
        alignment: Alignment.centerLeft,
        child: PillButton('Reset All Settings',
            variant: ButtonVariant.negative, onPressed: () => _confirmReset(context)),
      ),
      const PaneNote('Restores Fotufilm’s original settings. Your photographs and edits are not '
          'changed.'),
    ];
  }

  void _confirmReset(BuildContext context) {
    showModal(
      context,
      (close) => AlertCard(
        title: 'Reset All Settings?',
        message: 'This restores Fotufilm’s original settings. Your photos and edits will not '
            'change.',
        primary: 'Reset',
        variant: ButtonVariant.negative,
        cancel: 'Cancel',
        onCancel: close,
        onPrimary: () {
          _settings.resetAll();
          final defaultEngine = AppSettings.defaults['renderEngine'] as String?;
          if (defaultEngine != null && widget.editor.renderEngines.length > 1) {
            widget.editor.setRenderEngine(defaultEngine).ignore();
          }
          close();
        },
      ),
    );
  }

  // ── Output ──────────────────────────────────────────────────────────────────────────────

  List<Widget> _output() {
    final editor = widget.editor;
    final exports =
        ((editor.engine?.capabilities['imageExportTypes'] as List?) ?? const []).isNotEmpty;
    final hasPhotoControls = exports && (editor.supportsPhotoHDR || editor.supportsPhotoQuality);
    if (!hasPhotoControls) {
      return [
        const PaneHeading('Photos'),
        PaneNote(exports
            ? 'Photos export in standard dynamic range at full precision.'
            : 'This engine exports photos in standard dynamic range.'),
        ..._video(),
      ];
    }
    return [
      const PaneHeading('Photos'),
      if (editor.supportsPhotoHDR) ...[
        const SizedBox(height: 4),
        _SettingSwitch(label: 'HDR', setting: 'photoHDR', settings: _settings),
        _SettingPicker(
          label: 'HDR Transfer (PNG / AVIF / JXL)',
          setting: 'photoHDRTransfer',
          settings: _settings,
          options: const [
            PickerOption('pq', 'PQ (HDR10 · BT.2100)'),
            PickerOption('hlg', 'HLG (BT.2100)'),
          ],
        ),
        const PaneNote('HDR preserves highlights above 203-nit diffuse white across HEIC and JPEG '
            '(ISO 21496-1 gain map), 16-bit cICP PNG, AVIF, OpenEXR, and 32-bit Float TIFF — '
            'including prints with paper mats and film borders.'),
      ],
      if (editor.supportsPhotoQuality) ...[
        _SettingPicker(
          label: 'Photo Quality',
          setting: 'photoQuality',
          settings: _settings,
          options: const [PickerOption('accurate', 'Accurate'), PickerOption('fast', 'Fast')],
        ),
        const PaneNote('Accurate uses exact film curves. Fast uses an approximation to reduce '
            'processing time.'),
      ],
      ..._video(),
    ];
  }

  /// Video Quality, HDR and Video File Size where the engine's platform offers them, and the
  /// transport's Playback Quality where it plays movies.
  List<Widget> _video() {
    final exporter = widget.editor.exporter;
    final playable = widget.editor.engine?.capabilities['video'] == true;
    final hdr = exporter.videoTypes.any((t) => t['hdr'] == true);
    final bitrates = exporter.videoBitrates;
    if (!playable) return const [];
    return [
      const PaneHeading('Video'),
      _SettingPicker(
        label: 'Playback Quality',
        setting: 'videoPlaybackQuality',
        settings: _settings,
        options: [for (final (id, name, _) in playbackQualities) PickerOption(id, name)],
      ),
      const PaneNote(playbackQualityHelp),
      if (exporter.videoProcessingOffered) ...[
        _SettingPicker(
          label: 'Video Quality',
          setting: 'videoProcessing',
          settings: _settings,
          options: const [PickerOption('full', 'Full'), PickerOption('fast', 'Fast')],
        ),
        const PaneNote('Video quality sets the processing resolution. Full uses the source '
            'resolution; Fast processes at up to 1080p.'),
      ],
      if (hdr) ...[
        _SettingSwitch(label: 'HDR', setting: 'videoHDR', settings: _settings),
        _SettingPicker(
          label: 'Video HDR Transfer',
          setting: 'videoHDRTransfer',
          settings: _settings,
          options: const [
            PickerOption('pq', 'PQ (HDR10 · BT.2100)'),
            PickerOption('hlg', 'HLG (BT.2100)'),
          ],
        ),
        const PaneNote('HEVC 10-bit and ProRes movies write BT.2100 PQ (HDR10 with mastering '
            'metadata) or HLG; H.264 stays standard.'),
      ],
      if (bitrates.isNotEmpty) ...[
        _SettingPicker(
          label: 'Video File Size',
          setting: 'videoBitrate',
          settings: _settings,
          options: [
            for (final b in bitrates) PickerOption(b['id'] as String, b['label'] as String),
          ],
        ),
        const PaneNote('Automatic lets the encoder choose. ProRes keeps its own rate.'),
      ],
    ];
  }

  // ── Film Model ──────────────────────────────────────────────────────────────────────────

  /// The Mac app reads halation as a photo develops, so those settings reach the open photo.
  bool get _modelled => widget.editor.active != null && widget.editor.edit['stock'] != null;

  List<Widget> _filmModel() {
    final editor = widget.editor;
    String title(String field) => editor.catalogue.control(field)['title'] as String;
    return [
      if (!editor.isVogelEngine) ...[
        const PaneHeading('Grain'),
        _SettingPicker(
          label: title('grainModel'),
          setting: 'grainModel',
          settings: _settings,
          options: _choices('grainModel'),
        ),
        const PaneNote('Standard uses fast calibrated RMS noise, and Film lays the stock’s crystals '
            'at fixed places on the emulsion.'),
        const PaneHeading('Halation'),
        _SettingPicker(
          label: title('halationModel'),
          setting: 'halationModel',
          settings: _settings,
          options: _choices('halationModel'),
          onSet: (model) {
            if (_modelled) editor.change({'halationModel': model});
          },
        ),
        _SettingSwitch(
          label: title('estimatedHalation'),
          setting: 'estimatedHalation',
          settings: _settings,
          onSet: (on) {
            if (_modelled) editor.setProfile('estimatedHalation', on, grouped: false);
          },
        ),
        const PaneNote('Layered Transport simulates light moving through the film layers. In the '
            'browser, films with donor layers use Legacy. Estimated Halation Shape only affects '
            'Legacy.'),
      ],
      const PaneHeading('Color Separation'),
      _SettingSlider(label: title('couplerReach'), setting: 'couplerReach', settings: _settings),
      _SettingSlider(
          label: 'Red–Green', setting: 'couplerRedGreen', follows: 'couplerReach', settings: _settings),
      _SettingSlider(
          label: 'Green–Blue', setting: 'couplerGreenBlue', follows: 'couplerReach', settings: _settings),
      _SettingSlider(label: title('couplerSelf'), setting: 'couplerSelf', settings: _settings),
      const PaneNote('Separation sets how strongly neighboring film layers affect each other '
          'during development, for both color pairs together. Red–Green and Green–Blue adjust '
          'each pair separately. Edge Contrast controls sharpening caused by development.'),
      PaneNote(editor.isVogelEngine
          ? 'These defaults apply to photos you open from now on; each open photo keeps its own.'
          : 'Halation settings also change the open photo. The others apply to photos '
              'you open from now on; each open photo keeps its own.'),
      const SizedBox(height: 8),
      Align(
        alignment: Alignment.centerLeft,
        child: PillButton(
          'Restore Film Model',
          variant: ButtonVariant.negative,
          onPressed: filmModelAdjusted(_settings)
              ? () {
                  for (final key in filmModelSettings) {
                    _settings.set(key, AppSettings.defaults[key]);
                  }
                }
              : null,
        ),
      ),
    ];
  }
}

/// Settings over a phone's whole screen: Back and the title, the tabs, then each heading over a
/// card of its settings.
class _Page extends StatelessWidget {
  const _Page(
      {required this.tabs, required this.pane, required this.onBack, required this.children});
  final Widget tabs;
  final SettingsPane pane;
  final VoidCallback onBack;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final insets = MediaQuery.paddingOf(context);
    final sections = <(PaneHeading?, List<Widget>)>[];
    for (final child in children) {
      if (child is PaneHeading || sections.isEmpty) {
        sections.add((child is PaneHeading ? child : null, []));
      }
      if (child is! PaneHeading) sections.last.$2.add(child);
    }
    return PhoneStyle(
      child: ColoredBox(
        color: palette.page,
        child: DefaultTextStyle(
          style: editorText(context),
          child: Padding(
            padding: EdgeInsets.only(top: insets.top, left: insets.left, right: insets.right),
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              SizedBox(
                height: PhoneMetrics.topBar,
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: PhoneMetrics.barPadding),
                  child: Stack(alignment: Alignment.center, children: [
                    Align(
                      alignment: Alignment.centerLeft,
                      child: PhoneButton(
                          icon: 'fotu.ui.close', label: 'Close settings', onPressed: onBack),
                    ),
                    Semantics(
                      header: true,
                      child: Text('Settings',
                          style: editorText(context,
                              size: TextSizes.section, weight: FontWeight.w700)),
                    ),
                  ]),
                ),
              ),
              Padding(padding: const EdgeInsets.fromLTRB(16, 8, 16, 8), child: tabs),
              Expanded(
                child: ListView(
                  // Each tab starts at its top.
                  key: ValueKey(pane),
                  padding: EdgeInsets.fromLTRB(16, 0, 16, 24 + insets.bottom),
                  children: [
                    for (final (heading, rows) in sections) ...[
                      if (heading != null)
                        Padding(
                          padding: const EdgeInsets.fromLTRB(4, 18, 4, 8),
                          child: Text(heading.text.toUpperCase(),
                              style: capsText(context,
                                  color: palette.text.withValues(alpha: .6))),
                        ),
                      Container(
                        padding: const EdgeInsets.fromLTRB(14, 10, 14, 12),
                        decoration: BoxDecoration(
                            color: palette.panel, borderRadius: BorderRadius.circular(14)),
                        child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              for (final (i, row) in rows.indexed)
                                // A note stands clear of the next setting, which it is not about.
                                row is PaneNote && i < rows.length - 1
                                    ? Padding(padding: const EdgeInsets.only(bottom: 10), child: row)
                                    : row,
                            ]),
                      ),
                    ],
                  ],
                ),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}

/// A picker for a setting; null is its default choice. `onSet` also runs with each new value, for
/// a setting the open photo follows.
class _SettingPicker extends StatelessWidget {
  const _SettingPicker({
    required this.label,
    required this.setting,
    required this.settings,
    required this.options,
    this.onSet,
  });

  final String label, setting;
  final AppSettings settings;
  final List<PickerOption<String?>> options;
  final ValueChanged<String?>? onSet;

  @override
  Widget build(BuildContext context) {
    final value = settings.get<Object>(setting);
    final picker = PickerField<String?>(
      value: value is String ? value : null,
      options: options,
      onChanged: (next) {
        settings.set(setting, next);
        onSet?.call(next);
      },
    );
    // A phone has no room for the two side by side.
    if (PhoneStyle.of(context)) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Text(label, style: editorText(context)),
          const SizedBox(height: 6),
          picker,
        ]),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: Row(children: [
        Expanded(child: Text(label, style: editorText(context))),
        const SizedBox(width: 12),
        SizedBox(width: 220, child: picker),
      ]),
    );
  }
}

class _SettingSwitch extends StatelessWidget {
  const _SettingSwitch(
      {required this.label, required this.setting, required this.settings, this.onSet});
  final String label, setting;
  final AppSettings settings;
  final ValueChanged<bool>? onSet;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: SwitchRow(
          label: label,
          value: settings.get(setting) == true,
          onChanged: (next) {
            settings.set(setting, next);
            onSet?.call(next);
          },
        ),
      );
}

/// A slider from 0 to 3 in tenths. `follows`: the setting shown while this one has never been set
/// on its own.
class _SettingSlider extends StatelessWidget {
  const _SettingSlider(
      {required this.label, required this.setting, required this.settings, this.follows});
  final String label, setting;
  final String? follows;
  final AppSettings settings;

  @override
  Widget build(BuildContext context) {
    final own = settings.get<num>(setting);
    final followed = settings.get<num>(follows ?? setting);
    final value = (own ?? followed ?? 1).toDouble();
    final rest = (AppSettings.defaults[setting] as num?) ?? followed ?? 1;
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: AdjustmentRow(
        label: label,
        value: value,
        range: SliderRange(min: 0, max: 3, step: .1, def: rest.toDouble()),
        onChanged: (next) => settings.set(setting, (next * 10).round() / 10),
      ),
    );
  }
}

/// Reset Film Suggestions: greyed with nothing learned, as the Mac app's is.
class _ForgetButton extends StatefulWidget {
  const _ForgetButton({required this.suggestion, required this.learned});
  final FilmSuggestion suggestion;
  final bool learned;

  @override
  State<_ForgetButton> createState() => _ForgetButtonState();
}

class _ForgetButtonState extends State<_ForgetButton> {
  bool _forgotten = false;

  @override
  void initState() {
    super.initState();
    widget.suggestion.refresh();
  }

  @override
  Widget build(BuildContext context) => PillButton(
        _forgotten ? 'Film Suggestions Reset' : 'Reset Film Suggestions',
        onPressed: _forgotten || !widget.learned
            ? null
            : () => widget.suggestion.forget().then((_) {
                  if (mounted) setState(() => _forgotten = true);
                }).ignore(),
      );
}

/// The community packs installed where this person's films live: add more, or take one away with
/// its films.
class _FilmPacksSection extends StatefulWidget {
  const _FilmPacksSection({required this.packs});
  final FilmPacks packs;

  @override
  State<_FilmPacksSection> createState() => _FilmPacksSectionState();
}

class _FilmPacksSectionState extends State<_FilmPacksSection> {
  String? _notice;
  bool _busy = false;

  FilmPacks get packs => widget.packs;

  @override
  void initState() {
    super.initState();
    // Read afresh each time: another app may have added one since.
    packs.refresh().ignore();
  }

  Future<void> _run(Future<String?> Function() work, String failure) async {
    setState(() => _busy = true);
    String? notice;
    try {
      notice = await work();
    } catch (e) {
      notice = '$failure — $e';
    }
    if (mounted) {
      setState(() {
        _busy = false;
        _notice = notice;
      });
    }
  }

  Future<void> _import() => _run(() async {
        final files = await openFiles(acceptedTypeGroups: const [
          XTypeGroup(label: 'Film packs', extensions: [filmPackExtension]),
        ]);
        if (files.isEmpty) return _notice;
        final notice = PackNotice.of(
            await packs.importPaths([for (final f in files) f.path], quiet: true));
        return '${notice.title} — ${notice.message}';
      }, 'Pack not added');

  @override
  Widget build(BuildContext context) {
    final installed = packs.installed ?? const [];
    final disabled = _busy || packs.editor.exporting || packs.editor.exporter.busy;
    final muted = editorText(context, size: TextSizes.label, color: Palette.of(context).muted);
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      const PaneHeading('Film Packs'),
      if (installed.isEmpty)
        const PaneNote('No film packs are installed.')
      else
        for (final pack in installed)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 6),
            child: Row(children: [
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(pack['version'] != null ? '${pack['name']} v${pack['version']}' : '${pack['name']}'),
                  Text(
                    pack['problem'] as String? ??
                        ((pack['films'] as List?) ?? const []).join(', '),
                    style: muted,
                  ),
                ]),
              ),
              const SizedBox(width: 12),
              PillButton('Remove',
                  onPressed: disabled
                      ? null
                      : () => _run(() async {
                            await packs.remove(pack['packID'] as String);
                            return null;
                          }, 'Pack not removed')),
            ]),
          ),
      const SizedBox(height: 6),
      Align(
        alignment: Alignment.centerLeft,
        child: PillButton('Import Film Pack…', onPressed: disabled ? null : _import),
      ),
      if (_notice != null) PaneNote(_notice!),
    ]);
  }
}
