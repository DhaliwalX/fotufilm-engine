// The film's panel, the second stage, Film & Lab: the loaded film on a card that opens the
// films to change it to (ui/workspace/film_library.dart), its format on a slider and its development, which start open, then its grain, its glow and its
// colour separation, folded until wanted. A film with a fixed profile has none of its settings.
// A scanned negative's film is its reading (negative_panel.dart).
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import '../../model/editor.dart';
import '../../model/phone_decks.dart' show filmGrainFields, separationFields;
import '../kit/kit.dart';
import '../theme/theme.dart';
import '../workspace/film_library.dart' show FilmLibrary, ShownFilmRow;
import '../workspace/picture.dart';
import 'controls.dart';
import 'format_slider.dart';

/// A chosen format goes back to the camera's or the film's; otherwise which one is followed.
List<Widget> _following(EditorModel editor) {
  final camera = editor.active?.sensorGauge != null;
  if (editor.edit['format'] != null) {
    return [
      Align(
        alignment: Alignment.centerLeft,
        child: PillButton(camera ? 'Match the Camera' : 'Match the Film',
            onPressed: () => editor.change({'format': null})),
      ),
    ];
  }
  if (!camera) return const [Note('Following the film.')];
  final followed = followedFormat(editor);
  final name = editor.catalogue.filmFormats
      .where((f) => f['id'] == followed)
      .map((f) => f['name'] as String)
      .firstOrNull;
  return [Note('Following the camera: ${name ?? followed}.')];
}

List<Widget> filmPanel(InspectorControls c) => [
      LoadedFilmCard(editor: c.editor),
      if (c.hasFilm) ...[
        if (c.fixedSettings) const Note('Fixed profile: film settings are off.'),
        ?filmFormatSection(c),
        ?developmentSection(c),
        grainSection(c),
        ?glowSection(c),
        ?colourSeparationSection(c),
      ],
    ];

/// The loaded film at the head of its panel, its picture of the photograph and its name: a
/// dropdown of the films and presets, or what shows and hides them where the sidebar has them. In
/// the compact layout they are a dock of their own, in this one's place.
class LoadedFilmCard extends StatefulWidget {
  const LoadedFilmCard({super.key, required this.editor});
  final EditorModel editor;

  @override
  State<LoadedFilmCard> createState() => _LoadedFilmCardState();
}

class _LoadedFilmCardState extends State<LoadedFilmCard> with PointerTint {
  EditorModel get editor => widget.editor;

  /// The films, while they are open under the card.
  AnchoredOverlay? _films;

  void _choose() => editor.layout.compact
      ? editor.layout.choosePanel(Panel.film)
      : editor.layout.toggleFilms();

  /// Opens or closes the films as the editor says they are (View › Film Stocks opens them too).
  void _follow() {
    if (!mounted) return;
    final shown = editor.filmsShown &&
        !editor.filmsBeside &&
        !editor.layout.compact &&
        !editor.exporting;
    if (!shown) return _films?.close();
    if (_films != null) return;
    // The card may have been scrolled away.
    Scrollable.maybeOf(context)?.position.ensureVisible(context.findRenderObject()!,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtStart);
    _films = showAnchored(
      context,
      (context, close) => PopoverSurface(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: Metrics.filmDropdownHeight),
          child: ListenableBuilder(
            listenable: editor,
            builder: (context, _) => FilmLibrary(editor: editor, onClose: close),
          ),
        ),
      ),
      matchWidth: true,
    )..onClose = _closed;
  }

  /// However they were closed, the photograph is back on its own film, or on the one chosen.
  void _closed() {
    _films = null;
    editor
      ..tryEdit(null)
      ..setSearch('');
    editor.presets.setSearch('');
    if (editor.filmOpen) editor.toggleFilm();
  }

  @override
  void dispose() {
    // Another stage is on show, or another film's settings.
    if (_films case final films?) {
      WidgetsBinding.instance.addPostFrameCallback((_) => films.close());
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    WidgetsBinding.instance.addPostFrameCallback((_) => _follow());
    final palette = Palette.of(context);
    final stock = editor.selectedStock;
    final id = stock?['id'] as String?;
    final doc = editor.active;
    final ui.Image? picture = doc?.filmThumbnails[id ?? ''] ?? doc?.importPicture;
    final name = stock?['name'] as String? ?? 'Choose a Film…';
    return Padding(
      padding: Metrics.sectionCardGap,
      child: tinted(
        opensMenu: true,
        label: 'Loaded film',
        value: stock == null ? 'None' : name,
        expanded: editor.filmsBeside ? editor.sidebarOpen : _films != null,
        radius: Metrics.sectionCardRadius,
        onTap: doc == null ? null : _choose,
        child: Container(
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            color: palette.text.withValues(alpha: hovered && doc != null ? .08 : .04),
            borderRadius: BorderRadius.circular(Metrics.sectionCardRadius),
            border: Border.all(color: palette.border, width: .7),
          ),
          child: Row(children: [
            // Its picture develops while the card shows, as a library row's does.
            ShownFilmRow(
              editor: editor,
              id: id ?? '',
              child: Container(
                width: Metrics.stockThumb.width,
                height: Metrics.stockThumb.height,
                decoration: BoxDecoration(
                  color: palette.dark ? const Color(0x08FFFFFF) : const Color(0x07000000),
                  borderRadius: BorderRadius.circular(3),
                ),
                clipBehavior: Clip.antiAlias,
                child: picture != null
                    ? EnginePicture(picture, fit: BoxFit.contain)
                    : const Center(child: AppIcon('film', size: 18, color: Color(0xFF8D9097))),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(name,
                    overflow: TextOverflow.ellipsis,
                    style: editorText(context, weight: FontWeight.w600, height: 1.2)),
                const SizedBox(height: 1),
                Text(stock == null ? 'No film loaded' : 'Loaded film',
                    style: editorText(context, size: TextSizes.caption, color: palette.muted)),
              ]),
            ),
            const SizedBox(width: 6),
            AppIcon(editor.filmsBeside ? 'sidebar' : 'chevronDown', size: 16),
            const SizedBox(width: 2),
          ]),
        ),
      ),
    );
  }
}

/// The format, on its slider; a fixed profile has none.
Section? filmFormatSection(InspectorControls c) {
  if (c.fixedSettings) return null;
  final editor = c.editor;
  const rest = {'format': null};
  return Section(
    title: 'Film Format',
    changed: c.changed(values: rest),
    onReset: () => c.reset(values: rest),
    children: [
      FormatSlider(editor: editor),
      ..._following(editor),
    ],
  );
}

const _developmentFields = ['push', 'bleach', 'expired'];

/// How the film was developed, and how it had kept: push and pull, bleach bypass, its age.
Section? developmentSection(InspectorControls c) {
  final controls = c.profileControls(_developmentFields);
  return controls.isEmpty
      ? null
      : Section(
          title: 'Development',
          changed: c.changed(fields: _developmentFields),
          onReset: () => c.reset(fields: _developmentFields),
          children: controls,
        );
}

const _grainFields = ['grainMottle', 'grainModel', ...filmGrainFields];

Section grainSection(InspectorControls c) => Section(
      title: 'Grain',
      initiallyOpen: false,
      changed: c.changed(groups: const ['Character'], fields: _grainFields),
      onReset: () => c.reset(groups: const ['Character'], fields: _grainFields),
      children: [
        ...c.sliders('Character'),
        ...c.profileControls(_grainFields),
        newGrainPatternButton(c),
      ],
    );

/// How much grain, and its mottle.
List<Widget> grainControls(InspectorControls c) =>
    [...c.sliders('Character'), ...c.profileControls(const ['grainMottle'])];

List<Widget> grainModelControls(InspectorControls c) => c.profileControls(const ['grainModel']);

/// The crystal grain's own layers: Vogel's grain, and Halide's Film model.
List<Widget> filmGrainControls(InspectorControls c) => c.profileControls(filmGrainFields);

Widget newGrainPatternButton(InspectorControls c) =>
    PillButton('New Grain Pattern', expand: true, onPressed: c.editor.newGrainPattern);

const _glowFields = [
  'emulsionGlow',
  'halation',
  'halationReturn',
  'halationColour',
  'halationHaze',
  'antiHalation',
  'baseThickness',
  'pressurePlate',
  'estimatedHalation',
  'lensSoftness',
];

/// The light that spreads round bright areas: scattered in the emulsion, returned by the base
/// as halation, and added by a taking lens. Vogel has one halation model, so the choice of model
/// stands only while Halide renders.
Section? glowSection(InspectorControls c) {
  final controls = c.profileControls(_glowFields);
  final vogel = c.editor.isVogelEngine;
  if (vogel && controls.isEmpty) return null;
  return Section(
    title: 'Glow',
    initiallyOpen: false,
    changed: c.changed(fields: _glowFields),
    onReset: () => c.reset(fields: _glowFields),
    children: [
      if (!vogel)
        PickerField<String>(
          label: 'Halation Model',
          detail: c.catalogue.detail('halationModel'),
          value: c.edit['halationModel'] as String? ?? 'legacy',
          options: const [
            PickerOption('legacy', 'Legacy'),
            PickerOption('layered', 'Layered Transport'),
          ],
          onChanged: (v) => c.editor.change({'halationModel': v}),
        ),
      ...controls,
    ],
  );
}

/// The couplers and fringes, for a film that has any.
Section? colourSeparationSection(InspectorControls c) =>
    c.available.any(separationFields.take(4).contains)
        ? Section(
            title: 'Colour Separation',
            initiallyOpen: false,
            changed: c.changed(fields: separationFields),
            onReset: () => c.reset(fields: separationFields),
            children: c.profileControls(separationFields),
          )
        : null;
