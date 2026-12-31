import 'dart:convert';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart' show XFile;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/lens.dart';
import 'package:fotufilm_flutter/model/negative_document.dart';
import 'package:fotufilm_flutter/ui/inspector/controls.dart';
import 'package:fotufilm_flutter/ui/inspector/film_panel.dart';
import 'package:fotufilm_flutter/ui/inspector/inspector.dart';
import 'package:fotufilm_flutter/ui/inspector/lens_section.dart';
import 'package:fotufilm_flutter/ui/inspector/light_panel.dart';
import 'package:fotufilm_flutter/ui/inspector/negative_panel.dart';
import 'package:fotufilm_flutter/ui/inspector/panels.dart';
import 'package:fotufilm_flutter/ui/kit/kit.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:fotufilm_flutter/ui/workspace/film_library.dart';

/// An engine with one film, which has what the stages' sections are made of: its development,
/// its grain and its halation.
class _OneFilm implements EngineConnection {
  static const _controls = ['push', 'bleach', 'expired', 'halation', 'grainMottle'];

  @override
  Future<EngineReply> call(String method,
          [Map<String, dynamic> params = const {}, Uint8List? payload]) async =>
      EngineReply(<String, dynamic>{
        if (method == 'prepare') ...{
          'renderEngine': 'vogel',
          'stocks': ['gold200'],
          'catalogue': [
            {
              'id': 'gold200',
              'name': 'Kodak Gold 200',
              'readsNegative': true,
              'nativeFormat': '35mm',
              'defaultMedium': 'screen',
              'available': _controls,
              'media': [
                {'id': 'screen', 'name': 'Digital Reference'},
              ],
              'profile': {
                'available': _controls,
                'media': {
                  'screen': {'screenConversion': true},
                },
              },
            },
          ],
        },
      }, null);

  @override
  Future<EngineReply> callWithProgress(String method, Map<String, dynamic> params,
          void Function(Map<String, dynamic> progress) onProgress) =>
      call(method, params);

  @override
  Future<EngineReply> callInBackground(String method, Map<String, dynamic> params,
          [void Function(Map<String, dynamic> progress)? onProgress]) =>
      call(method, params);

  @override
  Future<EngineReply> callAside(String method, Map<String, dynamic> params) =>
      call(method, params);

  @override
  void cancel() {}
  @override
  void cancelBackground() {}
  @override
  bool get exportsInBackground => false;
  @override
  Map<String, dynamic> get capabilities => const {
        'renderEngines': [
          {'id': 'vogel', 'label': 'Vogel'},
        ],
      };
  @override
  int? get address => null;
  @override
  bool get picturesAreDisplayP3 => true;
  @override
  bool get opensPaths => false;
}

/// An engine with the lens profiles its app came with, if any, and those imported.
class _Lenses extends _OneFilm {
  _Lenses([this.bundled = const []]);
  final List bundled;
  List profiles = const [];

  @override
  bool get opensPaths => true;
  @override
  Future<EngineReply> call(String method,
      [Map<String, dynamic> params = const {}, Uint8List? payload]) async {
    switch (method) {
      case 'importLensCatalogue':
        profiles = params['profiles'] as List;
        return EngineReply(profiles.length, null);
      case 'lensCatalogue':
        return EngineReply([...profiles, ...bundled], null);
      case 'removeLensCatalogue':
        profiles = const [];
        return EngineReply(null, null);
      case 'lensPlan':
        return EngineReply(<String, dynamic>{'measurement': 'none', 'note': 'No profile.'}, null);
    }
    return super.call(method, params, payload);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Catalogue catalogue;
  setUpAll(() async {
    catalogue = await Catalogue.load();
    await IconLibrary.load();
  });

  /// An editor showing one photograph with `edit`.
  Future<EditorModel> showing(Json Function(Json edit) edit, {AppSettings? settings}) async {
    final editor = EditorModel(catalogue, settings: settings ?? AppSettings.memory());
    await editor.loadStocks(_OneFilm());
    editor.documents.add(PhotoDocument(
        path: '/a.png',
        handle: 1,
        width: 600,
        height: 400,
        history: History(edit(defaultEdit(catalogue)))));
    editor.activeIndex = 0;
    return editor;
  }

  Json onFilm(Json edit) => copyEdit(edit)..['stock'] = 'gold200';
  Json scanned(Json edit) => onFilm(edit)..['negative'] = newNegative('white', 2);

  /// The titles of the sections of `panel`, each with whether it starts open.
  List<(String, bool)> sections(EditorModel editor, Panel panel) => [
        for (final w in panelSections(panel, InspectorControls(editor)))
          if (w is Section) (w.title, w.initiallyOpen),
      ];

  Future<void> pumpInspector(WidgetTester tester, EditorModel editor) async {
    tester.view.physicalSize = const Size(320, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: PaletteScope(
        palette: Palette.darkPalette,
        child: ListenableBuilder(
          listenable: editor,
          builder: (context, _) => EditorInspector(editor: editor),
        ),
      ),
    ));
    await tester.pump();
  }

  group('the stages', () {
    test('a photograph is edited in three, in the order light takes: Capture, Film & Lab, Print',
        () async {
      final editor = await showing(onFilm);
      expect(editor.inspectorTabs, [Panel.light, Panel.film, Panel.print]);
      expect([for (final p in editor.inspectorTabs) editor.panelTitle(p)],
          ['Capture', 'Film & Lab', 'Print']);
      expect(editor.panelTitle(Panel.film, short: true), 'Film');
    });

    test('a scanned negative has its reading first, then its light, its print and its roll',
        () async {
      final editor = await showing(scanned);
      expect(editor.inspectorTabs, [Panel.film, Panel.light, Panel.print, Panel.roll]);
      expect([for (final p in editor.inspectorTabs) editor.panelTitle(p)],
          ['Negative', 'Adjust', 'Print', 'Roll']);
      expect(editor.panelTitle(Panel.film, short: true), 'Negative');
    });

    test('a photograph opens on its film, without one on Capture, and a negative on its reading',
        () async {
      expect((await showing(onFilm)).startingPanel, Panel.film);
      expect((await showing((e) => e)).startingPanel, Panel.light);
      expect((await showing(scanned)).startingPanel, Panel.film);
    });

    test('a canvas tool goes back to the stage it was opened from', () async {
      final editor = (await showing(onFilm))..setPanel(Panel.print);
      editor.toggleTool(Panel.selective);
      expect((editor.panel, editor.toolReturnsTo), (Panel.selective, Panel.print));
      editor.leaveTool();
      expect(editor.panel, Panel.print);
      // Leaving is not for a stage, which stays where it is.
      editor.leaveTool();
      expect(editor.panel, Panel.print);
    });
  });

  group('the films and presets', () {
    test('are listed in Film & Lab for the asking, and put away by another stage', () async {
      final editor = await showing(onFilm);
      final layout = editor.layout..layOut(1400);
      expect((editor.panel, editor.filmsShown), (Panel.film, false));
      layout.toggleFilms();
      expect(editor.filmsShown, isTrue);
      editor.setPanel(Panel.print);
      expect((editor.filmsShown, editor.filmOpen), (false, false));

      // From another stage, and with the inspector folded away, they come up at once.
      layout.toggleFilms();
      expect((editor.panel, editor.filmsShown), (Panel.film, true));
      layout.toggleInspector();
      expect(editor.filmsShown, isFalse);
      layout.toggleFilms();
      expect((editor.inspectorOpen, editor.filmsShown), (true, true));
      layout.toggleFilms();
      expect((editor.inspectorOpen, editor.filmsShown), (true, false));
    });

    testWidgets('Change lists them, a choice keeps them open, and Done goes back', (tester) async {
      final editor = (await tester.runAsync(() => showing(onFilm)))!;
      editor.layout.layOut(1400);
      await pumpInspector(tester, editor);
      expect(find.byType(FilmLibrary), findsNothing);
      await tester.tap(find.text('Change'));
      await tester.pumpAndSettle();
      expect(find.byType(FilmLibrary), findsOneWidget);
      expect(find.text('Film Format'), findsNothing);

      // Without a film they are all the stage shows, so there is nothing to go back to.
      await tester.tap(find.text('Normal'));
      await tester.pumpAndSettle();
      expect(editor.edit['stock'], isNull);
      expect(find.byType(FilmLibrary), findsOneWidget);
      expect(find.text('Done'), findsNothing);
      await tester.tap(find.text('Kodak Gold 200'));
      await tester.pumpAndSettle();
      expect(editor.edit['stock'], 'gold200');
      expect(find.byType(FilmLibrary), findsOneWidget);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(find.byType(FilmLibrary), findsNothing);
      expect(find.text('Film Format'), findsOneWidget);
    });

    testWidgets('a search is still in its field when they are listed again', (tester) async {
      final editor = (await tester.runAsync(() => showing(onFilm)))!;
      editor.layout.layOut(1400);
      await pumpInspector(tester, editor);
      editor.layout.toggleFilms();
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(EditableText), 'portra');
      await tester.pumpAndSettle();
      expect(find.text('No matching films.'), findsOneWidget);
      editor.layout.toggleFilms();
      await tester.pumpAndSettle();
      editor.layout.toggleFilms();
      await tester.pumpAndSettle();
      expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, 'portra');
    });

    test('a scanned negative has folders beside it instead', () async {
      final editor = await showing(scanned);
      final layout = editor.layout..layOut(1000);
      expect((editor.filmsShown, editor.foldersShown), (false, true));
      expect(layout.widths, (library: 250.0, inspector: 320.0));
      layout.toggleFilms();
      expect((editor.filmsShown, editor.foldersShown), (false, false));
      expect(layout.widths.library, 0);
      expect((await showing(onFilm)).foldersShown, isFalse);
    });
  });

  group('each stage\'s sections', () {
    test('Capture opens on Light and White Balance, the rest folded, the source inside', () async {
      final editor = await showing(onFilm);
      expect(sections(editor, Panel.light), [
        ('Light', true),
        ('White Balance', true),
        ('Color', false),
        ('Grade', false),
        ('Lens & Filters', false),
      ]);
      final balance = whiteBalanceSection(InspectorControls(editor));
      expect(balance.children.whereType<PickerField<String>>(), hasLength(1));
    });

    test('Film & Lab opens on Film Format and Development under the loaded film\'s card', () async {
      final editor = await showing(onFilm);
      final panel = panelSections(Panel.film, InspectorControls(editor));
      expect(panel.first, isA<LoadedFilmCard>());
      expect(sections(editor, Panel.film).take(4), [
        ('Film Format', true),
        ('Development', true),
        ('Grain', false),
        ('Glow', false),
      ]);
      // Without a film there is only the card, to choose one from.
      final none = await showing((e) => e);
      expect(panelSections(Panel.film, InspectorControls(none)).single, isA<LoadedFilmCard>());
    });

    test('Print opens on Output & Timing, with its frame folded and no Export among them',
        () async {
      final editor = await showing(onFilm);
      final print = panelSections(Panel.print, InspectorControls(editor));
      expect((print.first as Section).title, 'Output & Timing');
      expect((print.first as Section).initiallyOpen, isTrue);
      expect(sections(editor, Panel.print).skip(1).every((s) => !s.$2), isTrue);
      expect(sections(editor, Panel.print).map((s) => s.$1), isNot(contains('Export')));
    });

    test('a negative reads its film, base and density first, and adjusts light and balance',
        () async {
      final editor = await showing(scanned);
      expect(sections(editor, Panel.film), [
        ('Film Stock', true),
        ('Film Base', true),
        ('Density & Tone Curve', true),
        ('Picture Area', false),
        ('Scan Setup', false),
        ('Scan Correction', false),
        ('Noise', false),
      ]);
      // Its lens is the one it was photographed through, with no filters on it.
      expect(sections(editor, Panel.light), [
        ('Light', true),
        ('White Balance', true),
        ('Color', false),
        ('Grade', false),
        ('Lens', false),
      ]);
    });
  });

  group('a section that holds a change', () {
    test('says so, and is put back in one step', () async {
      final editor = await showing(onFilm);
      InspectorControls c() => InspectorControls(editor);
      final rest = (editor.edit['params'] as Map)['saturation'];
      expect(colorSection(c()).changed, isFalse);
      editor.setParam('saturation', .4);
      editor.endEdit();
      expect(colorSection(c()).changed, isTrue);
      expect(lightSection(c()).changed, isFalse);
      colorSection(c()).onReset!();
      expect(colorSection(c()).changed, isFalse);
      expect((editor.edit['params'] as Map)['saturation'], rest);
      editor.undo();
      expect((editor.edit['params'] as Map)['saturation'], .4);
    });

    test('a film control moved from where the film has it counts, and goes back to the film',
        () async {
      final editor = await showing(onFilm);
      InspectorControls c() => InspectorControls(editor);
      expect(developmentSection(c())!.changed, isFalse);
      editor.setProfile('push', 1, grouped: false);
      expect(developmentSection(c())!.changed, isTrue);
      expect(grainSection(c()).changed, isFalse);
      developmentSection(c())!.onReset!();
      expect((editor.edit['profile'] as Map).containsKey('push'), isFalse);
    });

    test('a negative\'s folded reading sections say what was set in them', () async {
      final editor = await showing(scanned);
      InspectorControls c() => InspectorControls(editor);
      expect(noiseSection(c()).changed, isFalse);
      editor.negatives.setLumaDenoise(.3);
      expect(noiseSection(c()).changed, isTrue);
      noiseSection(c()).onReset!();
      expect(noiseSection(c()).changed, isFalse);
      expect(scanCorrectionSection(c()).changed, isFalse);
      editor.negatives.setDensity(1.2);
      expect(scanCorrectionSection(c()).changed, isTrue);
    });
  });

  group('on screen', () {
    testWidgets('the stages are a plain segmented control, and a folded section shows its dot',
        (tester) async {
      final editor = (await showing(onFilm))..setPanel(Panel.light);
      await pumpInspector(tester, editor);
      for (final title in ['Capture', 'Film & Lab', 'Print']) {
        expect(find.text(title), findsOneWidget);
      }
      // Light is open; Color is folded, with nothing to say yet.
      expect(find.text('Exposure'), findsOneWidget);
      expect(find.text('Saturation'), findsNothing);
      expect(find.byKey(const ValueKey('sectionChanged')), findsNothing);
      editor.setParam('saturation', .4);
      editor.endEdit();
      await tester.pump();
      // Changed, it stays folded and says so, with Reset beside its title.
      expect(find.text('Saturation'), findsNothing);
      expect(find.byKey(const ValueKey('sectionChanged')), findsOneWidget);
      await tester.tap(find.text('Reset'));
      await tester.pump();
      expect((editor.edit['params'] as Map)['saturation'], isNot(.4));
      expect(find.byKey(const ValueKey('sectionChanged')), findsNothing);
    });

    testWidgets('a section opened by hand stays open through another stage and another launch',
        (tester) async {
      final settings = AppSettings.memory();
      final editor = (await showing(onFilm, settings: settings))..setPanel(Panel.light);
      await pumpInspector(tester, editor);
      await tester.tap(find.text('Color'));
      await tester.pumpAndSettle();
      expect(find.text('Saturation'), findsOneWidget);
      editor.setPanel(Panel.print);
      await tester.pumpAndSettle();
      editor.setPanel(Panel.light);
      await tester.pumpAndSettle();
      expect(find.text('Saturation'), findsOneWidget);
      // The next editor on this device finds it as it was left.
      final next = await showing(onFilm, settings: settings);
      expect(next.folds.isOpen('light/Color', initially: false), isTrue);
      // Folded again, as it starts, nothing is kept of it.
      await tester.tap(find.text('Color'));
      await tester.pumpAndSettle();
      expect(find.text('Saturation'), findsNothing);
      expect(settings.get<Map>('inspectorSections'), isNull);
    });

    testWidgets('a negative has the lens it was scanned through, and the one its film was exposed by',
        (tester) async {
      final editor = (await showing(scanned))..setPanel(Panel.light);
      editor.lens.profiles = [
        {'id': 'zoom', 'maker': 'Nikon', 'model': '35-70mm', 'cropFactor': 1, 'calibrations': [
          for (final focal in [35, 70])
            for (final f in [3.3, 8]) {'focalLength': focal, 'aperture': f},
        ]},
      ];
      await pumpInspector(tester, editor);
      await tester.ensureVisible(find.text('Lens'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Lens'));
      await tester.pumpAndSettle();
      expect(find.text('Scanning Lens'), findsOneWidget);
      expect(find.text('Film Lens Profile'), findsNothing);
      Json lens() => (editor.edit['negative'] as Map)['filmLens'] as Json;
      Section section() => lensAndFiltersSection(InspectorControls(editor));
      expect(section().changed, isFalse);
      SwitchRow row() => tester.widget(
          find.byWidgetPredicate((w) => w is SwitchRow && w.label == 'Film Camera Lens'));
      expect(row().value, isFalse);
      row().onChanged(true);
      await tester.pumpAndSettle();
      expect(section().changed, isTrue);
      expect(find.text('Film Lens Profile'), findsOneWidget);
      // Each lens is searched for among the installed profiles.
      expect(tester.widget<PickerField<String?>>(find.byType(PickerField<String?>)).search,
          'Search lens profiles');
      // A zoom's focal length, and an aperture, are asked for once its profile is chosen.
      expect(find.byKey(const ValueKey('filmLensFocalLength')), findsNothing);
      tester
          .widget<PickerField<String?>>(find.byType(PickerField<String?>))
          .onChanged('zoom');
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('filmLensFocalLength')), findsOneWidget);
      final aperture = tester.widget<PickerField<double?>>(find.byType(PickerField<double?>));
      expect([for (final o in aperture.options) o.label], ['Not Known', 'f/3.3', 'f/8']);
      aperture.onChanged(8);
      expect([lens()['profileID'], lens()['focalLength'], lens()['aperture']], ['zoom', null, 8]);
      expect(tester.takeException(), isNull);
      section().onReset!();
      expect((editor.edit['negative'] as Map).containsKey('filmLens'), isFalse);
      expect(section().changed, isFalse);
    });

    testWidgets('says when no lens profiles are installed, and takes a whole catalogue of them',
        (tester) async {
      final editor = (await showing(scanned))
        ..engine = _Lenses()
        ..setPanel(Panel.light);
      editor.negatives.setFilmLens({'enabled': true});
      await pumpInspector(tester, editor);
      await tester.ensureVisible(find.text('Lens'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Lens'));
      await tester.pumpAndSettle();
      expect(find.text(noLensProfiles), findsOneWidget);
      expect(find.text('Film Lens Profile'), findsNothing);
      // With both lenses on it is said once, over the one Lens Profiles.
      editor.change({'lens': {...defaultLens, 'enabled': true}});
      await tester.pumpAndSettle();
      expect(find.text(noLensProfiles), findsOneWidget);
      expect(find.byType(LensProfileLibrary), findsOneWidget);
      // The whole Lensfun database, as it converts, is 10 MB.
      final whole = jsonEncode([
        {'id': 'a', 'maker': 'Nikon', 'model': 'Nikon AF Nikkor 50mm f/1.8D', 'cropFactor': 1,
            'calibrations': [], 'source': ' ' * (10 << 20)},
      ]);
      expect(await editor.lens.import(XFile.fromData(utf8.encode(whole))), 1);
      await tester.pumpAndSettle();
      expect(find.text(noLensProfiles), findsNothing);
      expect(find.text('Film Lens Profile'), findsOneWidget);
    });

    testWidgets('lists the lens profiles the app came with, credits them, and removes only '
        'imported ones', (tester) async {
      Json lens(String id) =>
          {'id': id, 'maker': 'Nikon', 'model': 'Nikon $id', 'cropFactor': 1, 'calibrations': []};
      final editor = (await showing(onFilm))
        ..engine = _Lenses([{...lens('50mm'), 'bundled': true}])
        ..setPanel(Panel.light);
      editor.change({'lens': {...defaultLens, 'enabled': true}});
      await pumpInspector(tester, editor);
      Future<void> tap(String text) async {
        await tester.ensureVisible(find.text(text));
        await tester.pumpAndSettle();
        await tester.tap(find.text(text));
        await tester.pumpAndSettle();
      }

      await tap('Lens & Filters');
      expect(find.text(noLensProfiles), findsNothing);
      expect(find.text('Profile'), findsOneWidget);
      await tap('Lens Profiles · 1');
      expect(find.textContaining('Lensfun'), findsOneWidget);
      expect(find.text('Remove Imported Profiles'), findsNothing);
      await editor.lens.import(XFile.fromData(utf8.encode(jsonEncode([lens('85mm')]))));
      await tester.pumpAndSettle();
      expect(find.text('Lens Profiles · 2'), findsOneWidget);
      await tap('Remove Imported Profiles');
      expect([for (final p in editor.lens.profiles) p['id']], ['50mm']);
      expect(find.text('Remove Imported Profiles'), findsNothing);
      // One passed over for the app's own is said, and can still be removed.
      expect(find.textContaining('wrong amount'), findsNothing);
      editor.lens.profiles = [{...lens('50mm'), 'bundled': true, 'inPlaceOfImport': true}];
      editor.lens.notifyListeners();
      await tester.pumpAndSettle();
      expect(find.textContaining('wrong amount'), findsOneWidget);
      expect(find.text('Remove Imported Profiles'), findsOneWidget);
    });

    testWidgets('a canvas tool stands in the stages\' place, with the way back and Done',
        (tester) async {
      final editor = (await showing(onFilm))..setPanel(Panel.print);
      await pumpInspector(tester, editor);
      expect(find.text('Export Photo…'), findsOneWidget);
      editor.toggleTool(Panel.selective);
      await tester.pumpAndSettle();
      expect(find.text('Selective'), findsOneWidget);
      expect(find.text('Capture'), findsNothing);
      // The bar names the stage it goes back to; Export is the Print stage's alone.
      expect(find.text('Print'), findsOneWidget);
      expect(find.text('Export Photo…'), findsNothing);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(editor.panel, Panel.print);
      expect(find.text('Film & Lab'), findsOneWidget);
    });

    testWidgets('in the compact dock the film\'s card stands without a film too, and leads to the films',
        (tester) async {
      final editor = (await showing((e) => e))..layout.layOut(390);
      editor.layout.filmSettings();
      await pumpInspector(tester, editor);
      expect(find.text('Film Format'), findsNothing);
      await tester.tap(find.text('Choose a Film…'));
      await tester.pumpAndSettle();
      expect((editor.filmsShown, editor.inspectorOpen), (true, false));
      editor.chooseStock('gold200');
      editor.layout.filmSettings();
      await tester.pumpAndSettle();
      expect(find.text('Change'), findsOneWidget);
      expect(find.text('Film Format'), findsOneWidget);
    });

    testWidgets('the film format is a slider of the gauges, resting on the film\'s own',
        (tester) async {
      final editor = (await showing(onFilm))..setPanel(Panel.film);
      await pumpInspector(tester, editor);
      AdjustmentRow slider() => tester.widget(find.byKey(const ValueKey('format')));
      String named() => tester.widget<Text>(find.byKey(const ValueKey('namedValue'))).data!;
      final formats = [for (final f in catalogue.filmFormats) f['id']];
      // A stop a gauge, smallest to largest, the film's own named beside the label.
      expect((slider().range.min, slider().range.max, slider().range.step),
          (0, formats.length - 1, 1));
      expect(named(), '35 mm');
      expect(slider().value, formats.indexOf('35mm'));
      expect(find.text('Following the film.'), findsOneWidget);
      // Moved, it chooses another, in one step of the history however far it is dragged.
      slider().onChanged(formats.indexOf('16mm').toDouble());
      slider().onChanged(formats.indexOf('120').toDouble());
      slider().onEnd!();
      await tester.pump();
      expect(editor.edit['format'], '120');
      expect(named(), '120');
      expect(find.text('Match the Film'), findsOneWidget);
      // Back on the film's own stop it follows the film again.
      slider().onChanged(formats.indexOf('35mm').toDouble());
      slider().onEnd!();
      await tester.pump();
      expect(editor.edit['format'], isNull);
      editor.undo();
      expect(editor.edit['format'], '120');
      editor.undo();
      expect(editor.edit['format'], isNull);
    });

    testWidgets('a scanned negative\'s stages take its names, its reading first', (tester) async {
      final editor = await showing(scanned);
      await pumpInspector(tester, editor);
      for (final title in ['Negative', 'Adjust', 'Print', 'Roll']) {
        expect(find.text(title), findsWidgets);
      }
      expect(find.text('Capture'), findsNothing);
      expect(find.text('Film Stock'), findsOneWidget);
      expect(find.text('Density & Tone Curve'), findsOneWidget);
    });
  });
}
