// The film camera's lens on a scanned negative: the one the film was exposed through, corrected on
// the picture after the lens that scanned it. Nothing in the scan's file names it, so its profile
// and the setting it was used at are chosen here, or its faults set by the sliders.
import 'package:flutter/widgets.dart';

import '../../model/catalogue.dart';
import '../../model/editor.dart';
import '../../model/film_lens.dart';
import '../../model/lens.dart';
import '../kit/kit.dart';
import 'lens_section.dart';

class FilmLensSection extends StatelessWidget {
  const FilmLensSection({super.key, required this.editor});
  final EditorModel editor;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: editor.lens,
        builder: (context, _) => _build(context),
      );

  Widget _build(BuildContext context) {
    final lenses = editor.lens..load();
    final scans = editor.negatives;
    final catalogue = editor.catalogue;
    final lens = filmLensOf(scans.negative);
    final on = lens['enabled'] == true;
    final profileID = lens['profileID'] as String?;
    final profiles = lenses.profiles.where(coversFilmFrame).toList();
    final profile = profiles.where((p) => p['id'] == profileID).firstOrNull;
    final focal = profile == null ? null : focalRange(profile);
    final apertures = profile == null ? const <double>[] : aperturesOf(profile);
    final aperture = (lens['aperture'] as num?)?.toDouble();
    final amount = catalogue.catalogueSlider('lensAmount', 'Lens');
    final scanningLens = (editor.edit['lens'] as Map?)?['enabled'] == true;

    return Section(title: 'Film Camera Lens', children: [
      SwitchRow(
        label: 'Film Camera Lens',
        detail: 'Correct the lens the film was exposed through, on the picture alone. '
            'The film around it and the holder stay as they are.',
        value: on,
        onChanged: (v) => scans.setFilmLens({'enabled': v}),
      ),
      if (on) ...[
        if (profiles.isNotEmpty || profileID != null)
          PickerField<String?>(
            label: 'Film Lens Profile',
            search: 'Search lens profiles',
            detail: 'A lens profile measured on a full-frame camera or a larger one.',
            value: profileID,
            options: [
              const PickerOption(null, 'None'),
              for (final p in profiles)
                PickerOption(p['id'] as String, lensName(p)),
              if (profileID != null && profile == null)
                PickerOption(profileID, 'Profile not installed'),
            ],
            // Another lens was used at a setting of its own.
            onChanged: (id) => scans.setFilmLens(
                {'profileID': id, 'focalLength': null, 'aperture': null}),
          ),
        // The Scanning Lens says so, over the same Lens Profiles, while it is on.
        if (lenses.noneInstalled && !scanningLens) const Note(noLensProfiles),
        if (focal != null && focal.$2 > focal.$1)
          AdjustmentRow(
            key: const ValueKey('filmLensFocalLength'),
            label: 'Focal Length',
            detail: 'The focal length the zoom was set to.',
            value: ((lens['focalLength'] as num?)?.toDouble() ?? middleFocal(profile!))
                .clamp(focal.$1, focal.$2),
            range: SliderRange(min: focal.$1, max: focal.$2, step: 1, def: middleFocal(profile!)),
            unit: 'mm',
            displayUnitOnDesktop: true,
            onChanged: (v) => scans.setFilmLens({'focalLength': v}, group: 'focalLength'),
            onEnd: editor.endEdit,
          ),
        if (apertures.length > 1)
          PickerField<double?>(
            label: 'Aperture',
            detail: 'The aperture decides how dark the corners are. '
                'Where it is not known, the profile’s vignetting is left out.',
            value: aperture,
            options: [
              const PickerOption(null, 'Not Known'),
              for (final f in apertures) PickerOption(f, 'f/${apertureText(f)}'),
              if (aperture != null && !apertures.contains(aperture))
                PickerOption(aperture, 'f/${apertureText(aperture)}'),
            ],
            onChanged: (f) => scans.setFilmLens({'aperture': f}),
          ),
        if (profile != null)
          AdjustmentRow(
            key: const ValueKey('filmLensAmount'),
            label: amount.label,
            detail: amount.detail,
            value: ((lens['amount'] as num?) ?? 1) * 100,
            range: SliderRange(
                min: amount.min * 100, max: amount.max * 100, step: 1, def: amount.def * 100),
            ends: catalogue.sliderEnds('lensAmount'),
            onChanged: (v) => scans.setFilmLens({'amount': v / 100}, group: 'amount'),
            onEnd: editor.endEdit,
          ),
        for (final MapEntry(key: field, value: key) in filmLensSliders.entries)
          _slider(catalogue.catalogueSlider(field, 'Lens'), key, (lens[key] as num).toDouble()),
        if (!scanningLens) LensProfileLibrary(lenses: lenses),
        Note(scans.pickedArea == null
            ? 'Corrected on the frame found in the scan. Where that does not end at the '
                'picture’s own edges, set Picture Area under Negative.'
            : 'Corrected inside the picked Picture Area.'),
        Align(
          alignment: Alignment.centerLeft,
          child: QuietButton(
            label: 'Reset Film Camera Lens',
            onPressed: hasFilmLensAdjustments(lens)
                ? () => scans.setFilmLens({...defaultFilmLens, 'enabled': true})
                : null,
          ),
        ),
      ],
      PillButton(
        'Use on Whole Roll',
        expand: true,
        onPressed: scans.negative?['filmLens'] != null && scans.rollFrameCount >= 2
            ? scans.filmLensOnRoll
            : null,
      ),
    ]);
  }

  Widget _slider(SliderSpec s, String key, double value) => AdjustmentRow(
        key: ValueKey('filmLens-$key'),
        label: s.label,
        detail: s.detail,
        value: value,
        range: SliderRange(min: s.min, max: s.max, step: s.step, def: s.def),
        ends: editor.catalogue.sliderEnds(s.key),
        onChanged: (v) => editor.negatives.setFilmLens({key: v}, group: key),
        onEnd: editor.endEdit,
      );
}
