// The phone's editing groups: the inspector's three stages along the bottom, Capture, Film and
// Print, then the canvas tools, Select and Crop, each opening a sheet of pages. A scanned negative
// has the same three under its own names with its reading first, then its roll (Negative, Adjust,
// Print, Roll, Crop), and a movie keeps the three stages. A stage's pages are the sections of its
// panel, in the panel's order, so the controls are where they are on the desktop and behave as
// they do there.
import 'package:flutter/foundation.dart';

import 'catalogue.dart';
import 'editor.dart';
import 'negative_document.dart';

enum PhoneDeck {
  capture('Capture', 'fotu.deck.light'),
  film('Film', 'fotu.deck.film'),
  negative('Negative', 'fotu.tab.emulsion'),
  adjust('Adjust', 'fotu.deck.light'),
  print('Print', 'fotu.deck.print'),
  roll('Roll', 'fotu.deck.film'),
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
  // Capture, and a negative's Adjust.
  exposure('Light', 'fotu.tab.exposure'),
  balance('White Balance', 'fotu.tab.balance'),
  color('Color', 'fotu.tab.color'),
  grade('Grade', 'fotu.deck.grade'),
  filters('Filters', 'fotu.tab.filters'),
  correction('Lens', 'fotu.tab.correction'),
  longExposure('Long Exposure', 'fotu.tab.exposure'),
  hdr('HDR Highlights', 'fotu.tab.exposure'),
  // Film.
  films('Films', 'fotu.tab.films'),
  format('Format', 'fotu.ui.format'),
  lab('Development', 'fotu.tab.lab'),
  grain('Grain', 'fotu.tab.grain'),
  grainModel('Grain Model', 'fotu.deck.controls'),
  grainAdjust('Grain Layers', 'fotu.deck.controls'),
  halation('Glow', 'fotu.tab.halation'),
  emulsion('Separation', 'fotu.tab.emulsion'),
  // Print.
  output('Output', 'fotu.tab.output'),
  printAdjust('Timing', 'fotu.deck.controls'),
  printHdr('HDR', 'fotu.tab.exposure'),
  lamp('Lamp', 'fotu.tab.lamp'),
  frame('Frame', 'fotu.deck.frame'),
  // A scanned negative's reading, and its roll.
  negative('Film', 'fotu.tab.films'),
  filmBase('Film Base', 'fotu.tab.source'),
  pictureArea('Picture Area', 'fotu.deck.frame'),
  scanColour('Scan', 'fotu.tab.color'),
  lightSource('Light Source', 'fotu.tab.lamp'),
  roll('Roll', 'fotu.deck.film'),
  // The canvas tools.
  select('Select', 'fotu.tab.local'),
  crop('Crop', 'fotu.tab.geometry');

  const DeckPage(this.title, this.glyph);
  final String title, glyph;
}

/// The crystal grain's own controls.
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
              browser: editor.isBrowser,
              vogel: editor.isVogelEngine,
              halide: !editor.isVogelEngine)
          .isNotEmpty;

  /// The decks along the bottom, in order.
  List<PhoneDeck> get decks {
    final doc = editor.active;
    final movie = doc?.isMovie ?? false;
    if (isNegative(_edit)) {
      return [
        PhoneDeck.negative,
        PhoneDeck.adjust,
        if (offersPanel(_edit, 'print')) PhoneDeck.print,
        if (offersPanel(_edit, 'roll')) PhoneDeck.roll,
        PhoneDeck.crop,
      ];
    }
    return [
      PhoneDeck.capture,
      PhoneDeck.film,
      PhoneDeck.print,
      if (!movie) ...[PhoneDeck.select, PhoneDeck.crop],
    ];
  }

  /// The light's pages. A photograph's Capture has what is in front of the film too, its
  /// filters and its lens (a movie has neither), and the film's long exposure; a negative's
  /// Adjust keeps what acts on its print. Highlights above white are a scene's to keep.
  List<DeckPage> _lightPages({required bool capture}) {
    final movie = editor.active?.isMovie ?? false;
    return [
      DeckPage.exposure,
      DeckPage.balance,
      DeckPage.color,
      DeckPage.grade,
      if (capture && !movie) ...[if (!_fixed) DeckPage.filters, DeckPage.correction],
      if (capture && _available.contains('shutter')) DeckPage.longExposure,
      if (!printsNegative(_edit) && (editor.active?.headroom ?? 1) > 1) DeckPage.hdr,
    ];
  }

  /// A deck's pages for the shown photograph and film, in the order of its panel's sections.
  List<DeckPage> pages(PhoneDeck deck) => switch (deck) {
        PhoneDeck.capture => _lightPages(capture: true),
        PhoneDeck.adjust => _lightPages(capture: false),
        PhoneDeck.film => [
            DeckPage.films,
            if (_hasFilm) ...[
              if (!_fixed) DeckPage.format,
              DeckPage.lab,
              DeckPage.grain,
              if (_offers(const ['grainModel'])) DeckPage.grainModel,
              if (_offers(filmGrainFields)) DeckPage.grainAdjust,
              DeckPage.halation,
              if (_available.any(separationFields.take(4).contains)) DeckPage.emulsion,
            ],
          ],
        PhoneDeck.negative => [
            DeckPage.negative,
            DeckPage.filmBase,
            DeckPage.pictureArea,
            DeckPage.scanColour,
            if (editor.negatives.keepsLightFrames) DeckPage.lightSource,
          ],
        PhoneDeck.print => [
            DeckPage.output,
            if (_offers(printAdjustFields)) DeckPage.printAdjust,
            if (!_fixed && editor.supportsPrintHdr) DeckPage.printHdr,
            if (Catalogue.profileMedium(_edit, _stock)?['enlarger'] == true) DeckPage.lamp,
            if (!_fixed && editor.active != null && editor.printFrame.offered) DeckPage.frame,
          ],
        PhoneDeck.roll => [DeckPage.roll],
        PhoneDeck.select => [DeckPage.select],
        PhoneDeck.crop => [DeckPage.crop],
      };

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
