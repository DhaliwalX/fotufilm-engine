// The Print deck's output media: a strip of tiles with the photograph printed on each medium its
// film can go to, as the Films page shows the films.
import 'package:flutter/widgets.dart';

import '../inspector/controls.dart';
import '../inspector/print_panel.dart' show outputMedia;
import '../theme/theme.dart';
import '../workspace/film_library.dart' show ShownFilmRow;
import 'phone_films.dart' show PictureTile;

class PhoneMedia extends StatefulWidget {
  const PhoneMedia({super.key, required this.controls});
  final InspectorControls controls;

  @override
  State<PhoneMedia> createState() => _PhoneMediaState();
}

class _PhoneMediaState extends State<PhoneMedia> {
  static const _extent = PhoneMetrics.filmTile + PhoneMetrics.filmGap;
  final _strip = ScrollController();

  /// The film the strip was last brought round to the chosen medium for.
  Object? _placedFor;

  @override
  void dispose() {
    _strip.dispose();
    super.dispose();
  }

  void _place(int index) => WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_strip.hasClients) return;
        final position = _strip.position;
        _strip.jumpTo((index * _extent - (position.viewportDimension - _extent) / 2)
            .clamp(0, position.maxScrollExtent));
      });

  @override
  Widget build(BuildContext context) {
    final c = widget.controls;
    final doc = c.editor.active;
    final output = outputMedia(c);
    final film = c.edit['stock'] ?? '';
    if (_placedFor != film) {
      _placedFor = film;
      _place(output.choices.indexWhere((m) => m.value == output.selected));
    }
    return Semantics(
      container: true,
      label: 'Output medium',
      child: SizedBox(
        // Room for four lines: a medium is told from its maker's others by the end of its name.
        height: PhoneMetrics.filmTile + 58,
        child: ListView.builder(
          controller: _strip,
          scrollDirection: Axis.horizontal,
          // Tiles are built as they come into view, which is when their pictures develop.
          scrollCacheExtent: const ScrollCacheExtent.pixels(0),
          itemExtent: _extent,
          itemCount: output.choices.length,
          itemBuilder: (context, index) {
            final (:value, :name, :medium) = output.choices[index];
            return Padding(
              padding: const EdgeInsets.only(right: PhoneMetrics.filmGap),
              child: ShownFilmRow.medium(
                editor: c.editor,
                id: medium,
                child: PictureTile(
                  name: name,
                  nameLines: 4,
                  thumbnail: doc?.mediumThumbnails[medium] ?? doc?.importPicture,
                  selected: value == output.selected,
                  onPressed: doc == null ? null : () => output.choose(value),
                ),
              ),
            );
          },
        ),
      ),
    );
  }
}
