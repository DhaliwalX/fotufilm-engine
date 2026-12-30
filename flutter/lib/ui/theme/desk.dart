// The desk the library's prints lie on, in the light and dark appearances. The paper is white on
// both, and every shade is neutral, so nothing round a photograph colours it.
import 'package:flutter/widgets.dart';

import 'palette.dart';

class DeskColors {
  const DeskColors._({
    required this.surface,
    required this.ink,
    required this.faint,
    required this.onInk,
    required this.bar,
    required this.chosen,
    required this.tray,
    required this.hover,
    required this.edge,
  });

  /// The desk, what is written on it, and what is written on something filled with the ink.
  final Color surface, ink, faint, onInk;

  /// The controls that lie on the desk, and the bar over it for the picked photos; the shade at its
  /// sides, and there the folder chosen and the one under the pointer.
  final Color bar, tray, edge, chosen, hover;

  /// The desk in that shade.
  Color get side => Color.alphaBlend(edge, surface);

  static const paper = Color(0xFFFCFCFC);

  /// What a picture's place holds until it is read.
  static const unprinted = Color(0xFFD6D6D6);

  static const _light = DeskColors._(
    surface: Color(0xFFB2B4B6),
    ink: Color(0xFF171717),
    faint: Color(0xFF383838),
    onInk: Color(0xFFFFFFFF),
    bar: Color(0x99FFFFFF),
    chosen: Color(0x99FFFFFF),
    tray: Color(0xFFFFFFFF),
    hover: Color(0x1F000000),
    edge: Color(0x12000000),
  );

  /// A grey that reflects 9% of the light, half a photographer's grey card. What is written small
  /// stands on a darker one.
  static const _dark = DeskColors._(
    surface: Color(0xFF555555),
    ink: Color(0xFFFFFFFF),
    faint: Color(0xE6FFFFFF),
    onInk: Color(0xFF000000),
    bar: Color(0x47000000),
    chosen: Color(0x24FFFFFF),
    tray: Color(0xE63D3D3D),
    hover: Color(0x38000000),
    edge: Color(0x47000000),
  );

  static DeskColors of(BuildContext context) => Palette.of(context).dark ? _dark : _light;
}
