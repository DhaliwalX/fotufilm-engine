// The editor's icons: Fotufilm's own glyphs where the set has one, Material Symbols Rounded
// otherwise. Glyphs colour their primary layer with the text colour and their coloured parts with
// the system colours.
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../theme/theme.dart';

class IconLibrary {
  IconLibrary._(this._symbols, this._glyphs);

  final Map<String, String> _symbols;
  final Map<String, String> _glyphs;

  static late IconLibrary shared;

  static const iconGlyphs = {
    'film': 'fotu.deck.film',
    'expose': 'fotu.deck.light',
    'develop': 'fotu.tab.lab',
    'print': 'fotu.deck.print',
    'adjustments': 'fotu.deck.controls',
    'selective': 'fotu.tab.local',
    'crop': 'fotu.tab.geometry',
    'lens': 'fotu.deck.lens',
    'negatives': 'fotu.tab.films',
    'photoStrip': 'fotu.ui.contactsheet',
  };

  /// Bespoke two-tone 24×24 icons in Fotufilm's rounded-stroke glyph language.
  /// Entries keyed by glyph id override bundled glyph assets (e.g. `fotu.tab.geometry`);
  /// entries keyed by app icon name are resolved directly by [AppIcon].
  static const Map<String, String> _customIcons = {
    // Interlocking photographic crop blades with subtle framed aperture fill.
    'fotu.tab.geometry':
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">'
        '<rect x="7.35" y="7.35" width="9.3" height="9.3" rx="0.5" fill="currentColor" opacity="0.16"/>'
        '<path d="M6.5 3.5V16.25A1.25 1.25 0 0 0 7.75 17.5H20.5" fill="none" '
        'stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/>'
        '<path d="M3.5 6.5H16.25A1.25 1.25 0 0 1 17.5 7.75V20.5" fill="none" '
        'stroke="currentColor" stroke-width="1.75" stroke-linecap="round" stroke-linejoin="round"/>'
        '</svg>',
    // Auto-crop: corner viewfinder brackets framing a crisp 4-point sparkle.
    'autoCrop':
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">'
        '<rect x="7.25" y="7.25" width="9.5" height="9.5" rx="1.25" fill="currentColor" opacity="0.14"/>'
        '<path d="M4.25 9V6.25A2 2 0 0 1 6.25 4.25H9'
        'M15 4.25H17.75A2 2 0 0 1 19.75 6.25V9'
        'M19.75 15V17.75A2 2 0 0 1 17.75 19.75H15'
        'M9 19.75H6.25A2 2 0 0 1 4.25 17.75V15" fill="none" '
        'stroke="currentColor" stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"/>'
        '<path d="M12 7.5L13.15 10.85L16.5 12L13.15 13.15L12 16.5L10.85 13.15L7.5 12L10.85 10.85Z" '
        'fill="currentColor"/>'
        '</svg>',
    // Portrait: a sitter sharp before two soft lights.
    'portrait':
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">'
        '<circle cx="5.75" cy="8" r="2.75" fill="currentColor" opacity="0.28"/>'
        '<circle cx="18.75" cy="6.75" r="2.25" fill="currentColor" opacity="0.28"/>'
        '<circle cx="12" cy="9" r="3.5" stroke="currentColor" stroke-width="1.7"/>'
        '<path d="M5.25 20C5.6 16.7 8.3 14.75 12 14.75S18.4 16.7 18.75 20" '
        'stroke="currentColor" stroke-width="1.7" stroke-linecap="round"/>'
        '</svg>',
    // A photo kept: a flag on its pole, outlined until it is set.
    'flag':
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">'
        '<path d="M6.5 20.5V4.5H18L15.25 8.75L18 13H6.5" fill="none" stroke="currentColor" '
        'stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"/>'
        '</svg>',
    'flagFilled':
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">'
        '<path d="M6.5 20.5V4.5H18L15.25 8.75L18 13H6.5" fill="currentColor" stroke="currentColor" '
        'stroke-width="1.7" stroke-linecap="round" stroke-linejoin="round"/>'
        '</svg>',
    // A photo rejected: a cross in a ring, filled once it is.
    'reject':
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">'
        '<circle cx="12" cy="12" r="8" stroke="currentColor" stroke-width="1.7"/>'
        '<path d="M9.25 9.25L14.75 14.75M14.75 9.25L9.25 14.75" stroke="currentColor" '
        'stroke-width="1.7" stroke-linecap="round"/>'
        '</svg>',
    'rejectFilled':
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">'
        '<path fill-rule="evenodd" fill="currentColor" d="M12 3.15A8.85 8.85 0 1 1 12 20.85A8.85 8.85 0 1 1 12 3.15Z'
        'M8.65 9.85L10.8 12L8.65 14.15L9.85 15.35L12 13.2L14.15 15.35L15.35 14.15L13.2 12L15.35 9.85'
        'L14.15 8.65L12 10.8L9.85 8.65Z"/>'
        '</svg>',
    // Sort and filter: three lines, each shorter than the one above.
    'filter':
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">'
        '<path d="M4.5 7.5H19.5M7.5 12H16.5M10.25 16.5H13.75" fill="none" '
        'stroke="currentColor" stroke-width="1.75" stroke-linecap="round"/>'
        '</svg>',
    // Rotate 90° counter-clockwise (left): rounded photo frame + sweeping CCW arrow.
    'rotateLeft':
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">'
        '<rect x="4" y="11" width="10.5" height="9" rx="1.75" fill="currentColor" opacity="0.16"/>'
        '<rect x="4" y="11" width="10.5" height="9" rx="1.75" fill="none" '
        'stroke="currentColor" stroke-width="1.65" stroke-linejoin="round"/>'
        '<path d="M19.75 15.25V11.25A5 5 0 0 0 14.75 6.25H9.75" fill="none" '
        'stroke="currentColor" stroke-width="1.65" stroke-linecap="round" stroke-linejoin="round"/>'
        '<path d="M12.25 3.75L9.5 6.25L12.25 8.75" fill="none" '
        'stroke="currentColor" stroke-width="1.65" stroke-linecap="round" stroke-linejoin="round"/>'
        '</svg>',
    // Rotate 90° clockwise (right): symmetric twin of rotateLeft.
    'rotateRight':
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">'
        '<rect x="9.5" y="11" width="10.5" height="9" rx="1.75" fill="currentColor" opacity="0.16"/>'
        '<rect x="9.5" y="11" width="10.5" height="9" rx="1.75" fill="none" '
        'stroke="currentColor" stroke-width="1.65" stroke-linejoin="round"/>'
        '<path d="M4.25 15.25V11.25A5 5 0 0 1 9.25 6.25H14.25" fill="none" '
        'stroke="currentColor" stroke-width="1.65" stroke-linecap="round" stroke-linejoin="round"/>'
        '<path d="M11.75 3.75L14.5 6.25L11.75 8.75" fill="none" '
        'stroke="currentColor" stroke-width="1.65" stroke-linecap="round" stroke-linejoin="round"/>'
        '</svg>',
    // Flip horizontal (left ↔ right): solid + outlined mirrored wings across vertical axis.
    'flipHorizontal':
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">'
        '<path d="M12 3.75V20.25" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" opacity="0.42"/>'
        '<path d="M9.25 6.5L4.25 17.5H9.25Z" fill="currentColor" '
        'stroke="currentColor" stroke-width="1.4" stroke-linejoin="round"/>'
        '<path d="M14.75 6.5L19.75 17.5H14.75Z" fill="currentColor" fill-opacity="0.16" '
        'stroke="currentColor" stroke-width="1.55" stroke-linejoin="round"/>'
        '</svg>',
    // Flip vertical (top ↔ bottom): solid + outlined mirrored wings across horizontal axis.
    'flipVertical':
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">'
        '<path d="M3.75 12H20.25" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" opacity="0.42"/>'
        '<path d="M6.5 9.25L17.5 4.25V9.25Z" fill="currentColor" '
        'stroke="currentColor" stroke-width="1.4" stroke-linejoin="round"/>'
        '<path d="M6.5 14.75L17.5 19.75V14.75Z" fill="currentColor" fill-opacity="0.16" '
        'stroke="currentColor" stroke-width="1.55" stroke-linejoin="round"/>'
        '</svg>',
    // Four-corner crop: a frame leaning in perspective, with a handle on each corner.
    'fourCorners':
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">'
        '<path d="M7.5 6L18.5 4.75L19.5 18.5L4.5 19.25Z" fill="currentColor" fill-opacity="0.16" '
        'stroke="currentColor" stroke-width="1.55" stroke-linejoin="round"/>'
        '<circle cx="7.5" cy="6" r="2.1" fill="currentColor"/>'
        '<circle cx="18.5" cy="4.75" r="2.1" fill="currentColor"/>'
        '<circle cx="19.5" cy="18.5" r="2.1" fill="currentColor"/>'
        '<circle cx="4.5" cy="19.25" r="2.1" fill="currentColor"/>'
        '</svg>',
    // Pop out docked histogram into a floating panel over the canvas.
    'popOut':
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">'
        '<path d="M10 6H6.25A2.25 2.25 0 0 0 4 8.25V17.75A2.25 2.25 0 0 0 6.25 20H15.75A2.25 2.25 0 0 0 18 17.75V14" '
        'stroke="currentColor" stroke-width="1.65" stroke-linecap="round" stroke-linejoin="round"/>'
        '<path d="M14 4H20V10" stroke="currentColor" stroke-width="1.65" stroke-linecap="round" stroke-linejoin="round"/>'
        '<path d="M20 4L11.5 12.5" stroke="currentColor" stroke-width="1.65" stroke-linecap="round"/>'
        '</svg>',
    // Dock floating histogram back into the right inspector column.
    'dockRight':
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 24 24" fill="none">'
        '<rect x="3.75" y="4.75" width="16.5" height="14.5" rx="2.25" stroke="currentColor" stroke-width="1.65"/>'
        '<rect x="13.5" y="5.5" width="6" height="13" rx="1" fill="currentColor" opacity="0.24"/>'
        '<path d="M13.5 5V19" stroke="currentColor" stroke-width="1.65"/>'
        '</svg>',
  };

  static Future<void> load() async {
    final symbols = jsonDecode(
        await rootBundle.loadString('assets/generated/material-symbols.json')) as Map;
    final svgs = <String, String>{};
    for (final MapEntry(:key, :value) in symbols.entries) {
      final paths = (value['paths'] as List).map((d) => '<path d="$d"/>').join();
      svgs[key as String] =
          '<svg xmlns="http://www.w3.org/2000/svg" viewBox="${value['viewBox']}" fill="currentColor">$paths</svg>';
    }
    final manifest = await AssetManifest.loadFromAssetBundle(rootBundle);
    // All at once: in a browser each is a request, and the editor shows nothing until they are in.
    final glyphs = Map.fromEntries(await Future.wait([
      for (final asset in manifest.listAssets())
        if (asset.startsWith('assets/generated/glyphs/'))
          rootBundle.loadString(asset).then((svg) =>
              MapEntry(asset.split('/').last.replaceAll(RegExp(r'\.svg$'), ''), svg)),
    ]));
    for (final MapEntry(:key, :value) in _customIcons.entries) {
      if (key.startsWith('fotu.')) {
        glyphs[key] = value;
      } else {
        svgs[key] = value;
      }
    }
    shared = IconLibrary._(svgs, glyphs);
  }

  static final _system = RegExp(r'var\(--fotu-system(\w+),\s*(#[0-9A-Fa-f]{6})\)');

  String? glyph(String name, Palette palette) => _glyphs[name]?.replaceAllMapped(_system, (m) {
        final color = palette.systemColors[m[1]];
        if (color == null) return m[2]!;
        final argb = color.toARGB32();
        return '#${(argb & 0xFFFFFF).toRadixString(16).padLeft(6, '0')}';
      });

  String? symbol(String name) => _symbols[name];
}

/// An editor icon by its app name (`undo`, `film`, `histogram`, …), or a glyph of Fotufilm's set
/// by its own name (`fotu.conversion.graded-print`).
class AppIcon extends StatelessWidget {
  const AppIcon(this.name, {super.key, this.size = 20, this.color});
  final String name;
  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final glyph = name.startsWith('fotu.') ? name : IconLibrary.iconGlyphs[name];
    if (glyph != null) return Glyph(glyph, size: size, color: color);
    final svg = IconLibrary.shared.symbol(name) ?? IconLibrary.shared.symbol('film')!;
    final tint = color ?? DefaultTextStyle.of(context).style.color ?? Palette.of(context).text;
    return SvgPicture.string(svg,
        width: size, height: size, theme: SvgTheme(currentColor: tint), key: ValueKey('$name$tint'));
  }
}

/// A glyph of Fotufilm's set by its name (`fotu.slider.exposure.low`, …).
class Glyph extends StatelessWidget {
  const Glyph(this.name, {super.key, this.size = 20, this.color});
  final String name;
  final double size;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final svg = IconLibrary.shared.glyph(name, palette);
    if (svg == null) return SizedBox(width: size, height: size);
    final tint = color ?? DefaultTextStyle.of(context).style.color ?? palette.text;
    return SvgPicture.string(svg,
        width: size, height: size, theme: SvgTheme(currentColor: tint), key: ValueKey('$name$tint${palette.dark}'));
  }
}
