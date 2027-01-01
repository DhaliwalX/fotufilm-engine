// What's New opens once after an update to someone who used Fotufilm before, lists what this
// platform has, and lets the launch's other offers follow.
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/model/app_dialogs.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/whats_new.dart';
import 'package:fotufilm_flutter/ui/kit/icons.dart';
import 'package:fotufilm_flutter/ui/theme/theme.dart';
import 'package:fotufilm_flutter/ui/workspace/whats_new_dialog.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Catalogue catalogue;
  setUpAll(() async {
    catalogue = await Catalogue.load();
    await IconLibrary.load();
  });
  final newest = whatsNewReleases.first.version;

  test('after an update it opens once, and the other offers follow it', () {
    final settings = AppSettings.memory(keptBefore: true);
    final editor = EditorModel(catalogue, settings: settings);
    var resumed = 0;
    editor.whatsNew.launch(then: () => resumed++);
    expect(editor.dialogs.requested, AppDialog.whatsNew);
    expect(resumed, 0);
    editor.whatsNew.dialogClosed();
    expect(resumed, 1);

    final again = EditorModel(catalogue, settings: settings);
    again.whatsNew.launch(then: () => resumed++);
    expect(again.dialogs.requested, isNull);
    expect(resumed, 2);
  });

  test('someone new is not shown it, now or at the next launch', () {
    final settings = AppSettings.memory();
    final editor = EditorModel(catalogue, settings: settings);
    var resumed = 0;
    editor.whatsNew.launch(then: () => resumed++);
    expect(editor.dialogs.requested, isNull);
    expect(resumed, 1);
    expect(settings.get<String>(WhatsNew.seenKey), newest);
  });

  test('another dialog on show leaves it for the next launch', () {
    final settings = AppSettings.memory(keptBefore: true);
    final editor = EditorModel(catalogue, settings: settings);
    editor.dialogs.open = AppDialog.settings;
    editor.whatsNew.launch(then: () {});
    expect(settings.get<String>(WhatsNew.seenKey), isNull);
  });

  test('every feature has an icon', () {
    for (final item in [for (final release in whatsNewReleases) ...release.items]) {
      expect(IconLibrary.shared.glyph(item.icon, Palette.darkPalette), isNotNull, reason: item.icon);
    }
  });

  test('each platform lists only what it has', () {
    addTearDown(() => debugDefaultTargetPlatformOverride = null);
    List<String> titles(TargetPlatform platform) {
      debugDefaultTargetPlatformOverride = platform;
      return [for (final release in whatsNewHere) ...release.items.map((i) => i.title)];
    }

    expect(titles(TargetPlatform.macOS), containsAll(['A New Photo Library', 'HDR']));
    expect(titles(TargetPlatform.windows), isNot(contains('HDR')));
    expect(titles(TargetPlatform.android),
        ['New Films', 'Cleaner RAW Photos', 'Better Scanned Negatives', 'Tone Curve', 'Film Borders']);
  });

  for (final (name, size, page, button) in [
    ('a desktop window', const Size(1440, 900), false, 'Done'),
    ('a small window', const Size(700, 900), false, 'Done'),
    ('a phone', const Size(412, 892), true, 'Continue'),
  ]) {
    testWidgets('it lists every feature in $name', (tester) async {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      var closed = 0;
      await tester.pumpWidget(MediaQuery(
        data: MediaQueryData(size: size),
        child: Directionality(
          textDirection: TextDirection.ltr,
          child: PaletteScope(
            palette: Palette.darkPalette,
            child: Overlay(initialEntries: [
              OverlayEntry(builder: (_) => Center(child: WhatsNewDialog(onClose: () => closed++, page: page))),
            ]),
          ),
        ),
      ));
      for (final item in whatsNewHere.expand((r) => r.items)) {
        expect(find.text(item.title), findsOneWidget);
        expect(find.text(item.detail), findsOneWidget);
      }
      // The icons take the page's text colour.
      for (final icon in find.byType(AppIcon).evaluate()) {
        expect(DefaultTextStyle.of(icon).style.color, Palette.darkPalette.text);
      }
      await tester.tap(find.text(button));
      expect(closed, 1);
    });
  }
}
