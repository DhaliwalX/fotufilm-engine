// What's New: what the latest releases brought, shown once after an update and any time from the
// Help menu, the More menu or a phone's Settings. A browser's visitors installed nothing, so they
// are not shown it.
import 'package:flutter/foundation.dart';

import 'app_dialogs.dart';
import 'editor.dart';

/// One feature, and what it does in a sentence.
class WhatsNewItem {
  const WhatsNewItem(this.icon, this.title, this.detail, {this.on});

  /// An [AppIcon] name.
  final String icon;
  final String title, detail;

  /// The platforms that have it; all of them when null.
  final Set<TargetPlatform>? on;
}

/// What one version brought.
class WhatsNewRelease {
  const WhatsNewRelease(this.version, this.items);
  final String version;
  final List<WhatsNewItem> items;
}

const _desktop = {TargetPlatform.macOS, TargetPlatform.windows, TargetPlatform.linux};

/// The releases the dialog lists, newest first. It opens by itself once for each new first
/// release. Features belong here, not fixes, compared with the last full release rather than the
/// last beta.
const whatsNewReleases = [
  WhatsNewRelease('2.0', [
    WhatsNewItem('fotu.ui.photos', 'A New Photo Library',
        'Your photos lie on a desk as prints, by month, with their folders in a sidebar. Filter '
            'them by RAW, camera, lens or exposure.',
        on: _desktop),
    WhatsNewItem('fotu.deck.film', 'Try a Film Before You Choose It',
        'Point at a film in the list to see your photo on it.',
        on: _desktop),
    WhatsNewItem('fotu.tab.films', 'New Films',
        'Fuji 200, Fuji 400, and five cinema films: Vision3 50D, Vision3 200T, EXR 100T, '
            'Vision 500T and Eterna Vivid 160.'),
    WhatsNewItem('fotu.ui.photo', 'Cleaner RAW Photos',
        'Camera RAW files open with less noise, finer detail and fuller highlights.',
        on: {TargetPlatform.android}),
    WhatsNewItem('fotu.slider.hdrRange.high', 'HDR',
        'Develop highlights brighter than white, and export HDR photos and movies.',
        on: {TargetPlatform.macOS, TargetPlatform.linux}),
    WhatsNewItem('fotu.tab.source', 'Better Scanned Negatives',
        'Colors are better balanced, and an open photo can be read as a negative.'),
    WhatsNewItem('fotu.deck.grade', 'Tone Curve',
        'Shape the whole picture with one curve, or red, green and blue with their own.'),
    WhatsNewItem('fotu.deck.frame', 'Film Borders',
        'Film edges look like real developed film, in 35mm and 120.'),
    WhatsNewItem('fotu.deck.lens', 'Lens Profiles',
        'Over 1,500 lenses are built in, and Lens Correction picks yours.',
        on: _desktop),
    WhatsNewItem('fotu.tab.color', 'Color Space for Exports',
        'Save photos in Display P3, sRGB or Adobe RGB, and TIFF and PNG files in ProPhoto RGB '
            'too.',
        on: _desktop),
  ]),
];

/// The releases with the items this platform has, without those left empty.
List<WhatsNewRelease> get whatsNewHere => [
      for (final release in whatsNewReleases)
        if (release.items.where(_isHere).toList() case final items when items.isNotEmpty)
          WhatsNewRelease(release.version, items),
    ];

bool _isHere(WhatsNewItem item) => item.on?.contains(defaultTargetPlatform) ?? true;

class WhatsNew {
  WhatsNew(this.editor);
  final EditorModel editor;

  /// The newest release shown; not a setting, so Reset All Settings does not bring it back.
  static const seenKey = 'whatsNewSeen';

  VoidCallback? _then;

  /// At launch: opens the dialog where an update brought something, and runs `then` once it is
  /// closed, or straight away where it is not shown.
  void launch({required VoidCallback then}) {
    if (_isDue()) {
      _then = then;
      editor.dialogs.request(AppDialog.whatsNew);
    } else {
      then();
    }
  }

  bool _isDue() {
    final settings = editor.settings;
    final newest = whatsNewReleases.first.version;
    if (kIsWeb || settings.get<String>(seenKey) == newest) return false;
    // Someone new to Fotufilm has nothing to catch up on.
    if (settings.keptBefore && editor.dialogs.open != null) return false;
    settings.set(seenKey, newest);
    return settings.keptBefore && whatsNewHere.isNotEmpty;
  }

  void dialogClosed() {
    final then = _then;
    _then = null;
    then?.call();
  }
}
