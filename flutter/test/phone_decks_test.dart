import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/phone_decks.dart';
import 'package:fotufilm_flutter/ui/kit/adjustment.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Catalogue catalogue;
  setUpAll(() async => catalogue = await Catalogue.load());

  /// An editor showing one photograph with `edit`.
  EditorModel showing(Json Function(Json edit) edit, {double headroom = 1}) {
    final editor = EditorModel(catalogue)..layout.layOut(390);
    editor.documents.add(PhotoDocument(
        path: '/a.png',
        handle: 1,
        width: 600,
        height: 400,
        headroom: headroom,
        history: History(edit(defaultEdit(catalogue)))));
    editor.activeIndex = 0;
    return editor;
  }

  Json onFilm(Json edit) => copyEdit(edit)..['stock'] = 'gold200';

  group('the decks', () {
    test('a photograph has the three stages and the tools; without a film, Film is its films',
        () {
      final decks = showing((e) => e).layout.decks;
      expect(decks.decks, [
        PhoneDeck.capture,
        PhoneDeck.film,
        PhoneDeck.print,
        PhoneDeck.select,
        PhoneDeck.crop,
      ]);
      expect(decks.pages(PhoneDeck.film), [DeckPage.films]);
      expect(decks.pages(PhoneDeck.capture), [
        DeckPage.exposure,
        DeckPage.balance,
        DeckPage.color,
        DeckPage.grade,
        DeckPage.filters,
        DeckPage.correction,
      ]);
    });

    test('a film brings its format, development, grain and glow, in the panel\'s order', () {
      final decks = showing(onFilm).layout.decks;
      final pages = decks.pages(PhoneDeck.film);
      expect(pages.take(4), [DeckPage.films, DeckPage.format, DeckPage.lab, DeckPage.grain]);
      // Colour Separation waits for a film that has it, after the glow.
      expect(pages.last, DeckPage.halation);
      expect(pages, isNot(contains(DeckPage.emulsion)));
    });

    test('Print has its output and timing before its HDR, lamp and frame', () {
      final pages = showing(onFilm).layout.decks.pages(PhoneDeck.print);
      expect(pages.first, DeckPage.output);
      expect(pages.last, DeckPage.frame);
      if (pages.contains(DeckPage.printAdjust)) expect(pages[1], DeckPage.printAdjust);
    });

    test('only a photograph with light above white has HDR Highlights', () {
      final decks = showing(onFilm, headroom: 4).layout.decks;
      expect(decks.pages(PhoneDeck.capture).last, DeckPage.hdr);
      expect(showing(onFilm).layout.decks.pages(PhoneDeck.capture), isNot(contains(DeckPage.hdr)));
    });

    test('a scanned negative has its own row: its reading first, then its light, print and roll',
        () {
      final decks = showing((e) => copyEdit(e)..['negative'] = {'border': null}).layout.decks;
      expect(decks.decks, [
        PhoneDeck.negative,
        PhoneDeck.adjust,
        PhoneDeck.print,
        PhoneDeck.roll,
        PhoneDeck.crop,
      ]);
      expect(decks.pages(PhoneDeck.roll), [DeckPage.roll]);
      // Its Adjust keeps what acts on its print: no filters and no lens.
      expect(decks.pages(PhoneDeck.adjust),
          [DeckPage.exposure, DeckPage.balance, DeckPage.color, DeckPage.grade]);
    });
  });

  group('the sheet', () {
    test('a deck opens on its first page, keeps the page it was left on, and closes', () {
      final decks = showing(onFilm).layout.decks;
      decks.pressed(PhoneDeck.capture);
      expect((decks.open, decks.page), (PhoneDeck.capture, DeckPage.exposure));
      decks.choosePage(DeckPage.balance);
      decks.pressed(PhoneDeck.capture);
      expect(decks.open, isNull);
      decks.pressed(PhoneDeck.capture);
      expect(decks.page, DeckPage.balance);
    });

    test('Crop opens the crop tool, and another deck closes it', () {
      final editor = showing(onFilm);
      final decks = editor.layout.decks;
      decks.pressed(PhoneDeck.crop);
      expect(editor.crop.showing, isTrue);
      decks.pressed(PhoneDeck.capture);
      expect(editor.crop.showing, isFalse);
      expect(editor.panel.isTool, isFalse);
    });

    test('a negative\'s Picture Area page is a tool as Crop is', () {
      final editor = showing((e) => copyEdit(e)..['negative'] = {'border': null, 'reading': 2});
      final decks = editor.layout.decks, scans = editor.negatives;
      expect(decks.pages(PhoneDeck.negative).take(3),
          [DeckPage.negative, DeckPage.filmBase, DeckPage.pictureArea]);
      decks.show(PhoneDeck.negative);
      expect(scans.selectingArea, isFalse);
      // On the page the viewer shows the whole frame with the corners over it.
      decks.choosePage(DeckPage.pictureArea);
      expect(scans.selectingArea, isTrue);
      expect(editor.framing, isTrue);
      expect(editor.renderOptions(editor.active!)['cropMode'], isTrue);
      // Another page leaves the tool, keeping nothing that was not let go.
      decks.choosePage(DeckPage.filmBase);
      expect(scans.selectingArea, isFalse);
      expect(scans.pickedArea, isNull);
      // The deck comes back to the page it was left on, and so to the tool.
      decks.show(null);
      decks.show(PhoneDeck.negative, page: DeckPage.pictureArea);
      expect(scans.selectingArea, isTrue);
      // Another deck closes it, as it closes Crop.
      decks.show(PhoneDeck.adjust);
      expect(scans.selectingArea, isFalse);
      // Done keeps the corners on show and closes the sheet.
      decks.show(PhoneDeck.negative, page: DeckPage.pictureArea);
      decks.areaDone();
      expect(decks.open, isNull);
      expect(scans.selectingArea, isFalse);
      expect(scans.pickedArea, isNotNull);
      // So does the page's own Done, and Return.
      decks.show(PhoneDeck.negative, page: DeckPage.pictureArea);
      scans.finishArea();
      expect(decks.open, isNull);
    });

    test('a deck the photograph no longer offers closes', () {
      final editor = showing(onFilm);
      final decks = editor.layout.decks;
      decks.pressed(PhoneDeck.capture);
      editor.change({'negative': {'border': null}});
      expect(decks.open, isNull);
    });
  });

  test('the readout writes values signed, to the step, with their units', () {
    const ev = SliderRange(min: -3, max: 3, step: .05, def: 0);
    expect(readout(0, ev, 'EV'), '+0.0 EV');
    expect(readout(-0.25, ev, 'EV'), '-0.3 EV');
    const signed = SliderRange(min: -1, max: 1, step: .01, def: 0);
    expect(readout(-0.001, signed, ''), '+0.00');
    expect(readout(.25, signed, ''), '+0.25');
    const grain = SliderRange(min: 0, max: 2, step: .01, def: 1);
    expect(readout(1, grain, '×'), '1.00×');
    const preflash = SliderRange(min: 0, max: .25, step: .005, def: 0);
    expect(readout(.1, preflash, '%', scale: 100), '10%');
    const kelvin = SliderRange(min: 2000, max: 12000, step: 1, def: 6504);
    expect(readout(6504, kelvin, 'K'), '6504 K');
  });
}
