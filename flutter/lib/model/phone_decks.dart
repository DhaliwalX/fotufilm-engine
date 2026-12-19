// The phone's editing groups: Film Strip, Grain, Lens, Print and Light & Color along the bottom,
// then Select and Crop, each opening a sheet of pages. A scanned negative has its own row (Film
// Strip, Negative, Print, Light & Color, Crop), and a movie keeps Film Strip, Grain, Print and
// Light & Color. Each page holds sections of the inspector's panels, so the controls behave as
// they do on the desktop.
import 'package:flutter/foundation.dart';

import 'catalogue.dart';
import 'editor.dart';
import 'negative_document.dart';

enum PhoneDeck {
  film('Film Strip', 'fotu.deck.film'),
  negative('Negative', 'fotu.tab.emulsion'),
  grain('Grain', 'fotu.tab.grain'),
  lens('Lens', 'fotu.deck.lens'),
  print('Print', 'fotu.deck.print'),
  light('Light & Color', 'fotu.deck.light'),
  select('Select', 'fotu.tab.local'),
  crop('Crop', 'fotu.tab.geometry');

  const PhoneDeck(this.title, this.glyph);
  final String title, glyph;

  /// The canvas tool a deck opens: the viewer shows the tool's picture while it is open.
  Panel? get tool => switch (this) {
        select => Panel.selective,
        crop => Panel.crop,
        _ => null,
      };
}

enum DeckPage {
  films('Films', 'fotu.tab.films'),
  halation('Glow', 'fotu.tab.halation'),
  emulsion('Emulsion', 'fotu.tab.emulsion'),
  lab('Lab', 'fotu.tab.lab'),
  format('Format', 'fotu.ui.format'),
  negative('Film', 'fotu.tab.films'),
  filmBase('Film Base', 'fotu.tab.source'),
  pictureArea('Picture Area', 'fotu.deck.frame'),
  scanColour('Colour', 'fotu.tab.color'),
  lightSource('Light Source', 'fotu.tab.lamp'),
  roll('Roll', 'fotu.deck.film'),
  grain('Grain', 'fotu.tab.grain'),
  grainModel('Model', 'fotu.deck.controls'),
  grainAdjust('Adjust', 'fotu.deck.controls'),
  filters('Filters', 'fotu.tab.filters'),
  correction('Correction', 'fotu.tab.correction'),
  output('Output', 'fotu.tab.output'),
  printHdr('HDR', 'fotu.tab.exposure'),
  printAdjust('Adjust', 'fotu.deck.controls'),
  frame('Frame', 'fotu.deck.frame'),
  lamp('Lamp', 'fotu.tab.lamp'),
  exposure('Exposure', 'fotu.tab.exposure'),
  balance('Balance', 'fotu.tab.balance'),
  color('Color', 'fotu.tab.color'),
  grade('Grade', 'fotu.deck.grade'),
  hdr('HDR Highlights', 'fotu.tab.exposure'),
  select('Select', 'fotu.tab.local'),
  crop('Crop', 'fotu.tab.geometry');

  const DeckPage(this.title, this.glyph);
  final String title, glyph;
}

/// The film grain model's own controls.
const filmGrainFields = [
  'filmGrainSize',
  'filmColourGrain',
  'filmRedLayer',
  'filmGreenLayer',
  'filmBlueLayer',
  'filmScanSoftness',
];

/// The colour separation's controls; the first four tell whether a film has any.
const separationFields = [
  'couplers',
  'couplerReach',
  'couplerSelf',
  'chromaticFringeAmount',
  'chromaticFringeRadius',
];

/// The one exposure control shown first in the Print Output section: the print's own exposure,
/// on every timed medium. Paper Exposure is the enlarger lamp's light and lives with the lamp;
/// Scan Exposure does on a screen conversion what Print Exposure does, so the panel shows it only
/// on an edit that sets it ([legacyExposureFields]).
const printExposureFields = [
  'printExposure',
];

/// Exposure controls Print Exposure took over, shown only while an edit sets them away from
/// their rest, so an older edit's value stays visible and can be reset.
const legacyExposureFields = [
  'screenExposure',
];

/// The print's own colour, in CC, on every medium a colour print is timed on: one set of
/// sliders where a screen conversion, an enlarger and a release printer each had their own.
const printColourFields = [
  'printCyan',
  'printMagenta',
  'printYellow',
];

/// Colour controls Print Colour took over: the screen conversion's keys and the release
/// printer's lights, shown only while an edit sets them away from their rest.
const legacyColourFields = [
  'screenCyan',
  'screenMagenta',
  'screenYellow',
  'printerRed',
  'printerGreen',
  'printerBlue',
];

/// What each medium does to the print's contrast, its tone at the ends, and how it is viewed:
/// in that order on every medium, after exposure and colour.
const printContrastFields = [
  'screenGrade',
  'labScanLook',
  'labScanDodging',
  'printCorrection',
  'outputSoftness',
];
const printToneFields = [
  'highlightDetail',
  'shadowDetail',
];
const printViewingFields = [
  'printSurface',
  'negativeViewing',
];

/// The lamp a print is viewed under. The viewer adapts to it, so only the dyes' metamerism
/// shows (under 2 ΔE between D50 and D65): shown only while an edit sets it away from the
/// medium's reference light.
const legacyViewingFields = [
  'printLight',
];

/// The print's own controls after its exposure and colour.
const printSecondaryAdjustFields = [
  ...printContrastFields,
  ...printToneFields,
  ...printViewingFields,
];

/// The print's or the screen conversion's own controls, in the order every medium shows them:
/// exposure, colour, contrast, tone, viewing.
const printAdjustFields = [
  ...printExposureFields,
  ...legacyExposureFields,
  ...printColourFields,
  ...legacyColourFields,
  ...printSecondaryAdjustFields,
  ...legacyViewingFields,
];

/// Which decks and pages the shown photograph offers, and which is open.
class PhoneDecks extends ChangeNotifier {
  PhoneDecks(this.editor) {
    editor.addListener(_settle);
  }
  final EditorModel editor;

  /// The open deck; none while the sheet is closed.
  PhoneDeck? open;

  /// The page each deck was left on.
  final Map<PhoneDeck, DeckPage> _pages = {};

  Json get _edit => editor.edit;
  Json? get _stock => editor.selectedStock;
  bool get _hasFilm => _edit['stock'] != null;
  bool get _fixed => (_stock?['profile'] as Map?)?['settings'] == 'fixed';
  List get _available => (_stock?['available'] as List?) ?? const [];

  bool _offers(List<String> fields) =>
      !_fixed &&
      editor.catalogue
          .profileFields(fields, _edit, _stock,
              vogelOnly: editor.isVogelOnly,
              vogel: editor.isVogelEngine,
              halide: !editor.isVogelEngine)
          .isNotEmpty;

  /// The decks along the bottom, in order.
  List<PhoneDeck> get decks {
    final doc = editor.active;
    final movie = doc?.isMovie ?? false;
    if (isNegative(_edit)) {
      return [
        PhoneDeck.film,
        PhoneDeck.negative,
        if (offersPanel(_edit, 'print')) PhoneDeck.print,
        PhoneDeck.light,
        PhoneDeck.crop,
      ];
    }
    return [
      PhoneDeck.film,
      PhoneDeck.grain,
      if (!movie) PhoneDeck.lens,
      PhoneDeck.print,
      PhoneDeck.light,
      if (!movie) ...[PhoneDeck.select, PhoneDeck.crop],
    ];
  }

  /// A deck's pages for the shown photograph and film.
  List<DeckPage> pages(PhoneDeck deck) {
    final negative = isNegative(_edit);
    return switch (deck) {
      // A negative's films are its only page: the reading is the Negative deck's.
      PhoneDeck.film => [
          DeckPage.films,
          if (_hasFilm && !negative) ...[
            DeckPage.halation,
            if (_available.any(separationFields.take(4).contains)) DeckPage.emulsion,
            DeckPage.lab,
            if (!_fixed) DeckPage.format,
          ],
        ],
      PhoneDeck.negative => [
          DeckPage.negative,
          DeckPage.filmBase,
          DeckPage.pictureArea,
          DeckPage.scanColour,
          if (editor.negatives.keepsLightFrames) DeckPage.lightSource,
          if (offersPanel(_edit, 'roll')) DeckPage.roll,
        ],
      PhoneDeck.grain => [
          DeckPage.grain,
          if (_hasFilm && _offers(const ['grainModel'])) DeckPage.grainModel,
          if (_hasFilm && _offers(filmGrainFields)) DeckPage.grainAdjust,
        ],
      PhoneDeck.lens => [if (!_fixed) DeckPage.filters, DeckPage.correction],
      PhoneDeck.print => [
          DeckPage.output,
          if (!_fixed && editor.supportsPrintHdr) DeckPage.printHdr,
          if (_offers(printAdjustFields)) DeckPage.printAdjust,
          if (!_fixed && editor.active != null) DeckPage.frame,
          if (Catalogue.profileMedium(_edit, _stock)?['enlarger'] == true) DeckPage.lamp,
        ],
      PhoneDeck.light => [
          DeckPage.exposure,
          DeckPage.balance,
          DeckPage.color,
          DeckPage.grade,
          if (!printsNegative(_edit) && (editor.active?.headroom ?? 1) > 1) DeckPage.hdr,
        ],
      PhoneDeck.select => [DeckPage.select],
      PhoneDeck.crop => [DeckPage.crop],
    };
  }

  /// The open deck's page: the one it was left on while the photograph still offers it, else
  /// its first.
  DeckPage? get page {
    final deck = open;
    if (deck == null) return null;
    final offered = pages(deck);
    final left = _pages[deck];
    return left != null && offered.contains(left) ? left : offered.first;
  }

  /// A deck's button: it opens the deck, or closes it when it is the one open.
  void pressed(PhoneDeck deck) => show(open == deck ? null : deck);

  /// Opens `deck` (none closes the sheet), on `page` if given. A tool's deck opens the tool, and
  /// leaving it closes the tool.
  void show(PhoneDeck? deck, {DeckPage? page}) {
    editor.endEdit();
    final leaving = open?.tool;
    open = deck;
    if (deck != null && page != null) _pages[deck] = page;
    final tool = deck?.tool;
    if (tool != null) {
      editor.setPanel(tool);
    } else if (leaving != null && editor.panel == leaving) {
      editor.toggleTool(leaving);
    }
    _followArea();
    notifyListeners();
  }

  /// The photograph whose picture area the Picture Area page is picking.
  PhotoDocument? _areaOf;

  /// A scanned negative's Picture Area page is a tool as Crop is: while it is the open page the
  /// viewer shows the whole frame with the area's four corners over it, and leaving the page
  /// closes it with the corners as they were last let go.
  void _followArea() {
    final scans = editor.negatives;
    final picking = open != null && page == DeckPage.pictureArea;
    if (picking && !scans.selectingArea) {
      _areaOf = editor.active;
      scans.toggleArea();
    } else if (!picking && scans.selectingArea) {
      scans.leaveArea();
    }
    if (!picking) _areaOf = null;
  }

  /// Done on the Picture Area page: the corners on show are the area, and the sheet closes.
  void areaDone() {
    editor.negatives.finishArea();
    if (open != null && page == DeckPage.pictureArea) show(null);
  }

  void choosePage(DeckPage page) {
    final deck = open;
    if (deck == null || page == this.page) return;
    editor.endEdit();
    _pages[deck] = page;
    _followArea();
    notifyListeners();
  }

  /// The photograph changed what it offers: a deck it no longer has closes.
  void _settle() {
    final deck = open;
    if (deck != null && !decks.contains(deck)) return show(null);
    // The area's tool closed under its page: for another photograph it opens again, and one
    // finished with, by Done or Return, closes the sheet as Crop's Done does.
    if (deck != null && page == DeckPage.pictureArea && !editor.negatives.selectingArea) {
      if (editor.active != _areaOf) {
        _followArea();
      } else {
        show(null);
      }
    }
  }
}
