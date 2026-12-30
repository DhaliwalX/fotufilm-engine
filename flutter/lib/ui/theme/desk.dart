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
    required this.line,
    required this.edge,
    required this.paperBelow,
  });

  /// The desk, what is written on it, and what is written on something filled with the ink.
  final Color surface, ink, faint, onInk;

  /// The controls that lie on the desk, what is chosen among them, a line across it, and the
  /// place that says how many more piles there are.
  final Color bar, chosen, line, edge;

  /// The prints under the top one of a pile, in its shade.
  final Color paperBelow;

  static const paper = Color(0xFFFCFCFC);

  /// What a picture's place holds until it is read.
  static const unprinted = Color(0xFFD6D6D6);

  static const _light = DeskColors._(
    surface: Color(0xFFB2B4B6),
    ink: Color(0xFF171717),
    faint: Color(0xFF383838),
    onInk: Color(0xFFFFFFFF),
    bar: Color(0x99FFFFFF),
    chosen: Color(0xFFFFFFFF),
    line: Color(0x1F000000),
    edge: Color(0x12000000),
    paperBelow: Color(0xFFE0E0E0),
  );

  static const _dark = DeskColors._(
    surface: Color(0xFF2A2B2D),
    ink: Color(0xFFFFFFFF),
    faint: Color(0xFFB5B5B5),
    onInk: Color(0xFF000000),
    bar: Color(0x24FFFFFF),
    chosen: Color(0x47FFFFFF),
    line: Color(0x24FFFFFF),
    edge: Color(0x33000000),
    paperBelow: Color(0xFFCCCCCC),
  );

  static DeskColors of(BuildContext context) => Palette.of(context).dark ? _dark : _light;
}
