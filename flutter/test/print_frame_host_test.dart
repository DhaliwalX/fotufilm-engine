// Print Frame on a host that draws none (Linux, Windows, Android): nothing offers a frame, and an
// edit that names one, from another computer or an older version, still develops and exports.
import 'dart:ui';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/engine/engine.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';
import 'package:fotufilm_flutter/model/edit.dart';
import 'package:fotufilm_flutter/model/editor.dart';
import 'package:fotufilm_flutter/model/phone_decks.dart';

class _Engine implements EngineConnection {
  _Engine(this.capabilities);
  @override
  final Map<String, dynamic> capabilities;
  @override
  Future<EngineReply> call(String method,
          [Map<String, dynamic> params = const {}, Uint8List? payload]) async =>
      EngineReply(const <String, dynamic>{}, null);
  @override
  bool get opensPaths => true;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Catalogue catalogue;
  setUpAll(() async => catalogue = await Catalogue.load());

  (EditorModel, PhotoDocument) framed(Map<String, dynamic> capabilities) {
    final editor = EditorModel(catalogue)
      ..stocks = [<String, dynamic>{'id': 'portra400'}]
      ..engine = _Engine(capabilities);
    final doc = PhotoDocument(
        path: '/a.jpg', handle: 1, width: 600, height: 400, identity: 'id:/a.jpg',
        history: History(defaultEdit(catalogue)
          ..['stock'] = 'portra400'
          ..['printFrame'] = 'mount'));
    editor.documents.add(doc);
    editor.activeIndex = 0;
    return (editor, doc);
  }

  test('a host that draws no frames offers none and sends none', () {
    final (editor, doc) = framed(const {'printFrames': false});
    expect(editor.printFrame.offered, isFalse);
    expect(editor.renderOptions(doc)['printFrame'], isNull);
    expect(editor.printFrame.request(doc.edit), isNull);
    expect(editor.printFrame.shown(doc, const Size(600, 400)), const Size(600, 400));
    expect(PhoneDecks(editor).pages(PhoneDeck.print), isNot(contains(DeckPage.frame)));
  });

  test('a host that draws frames, or does not say, keeps them', () {
    for (final capabilities in const [{'printFrames': true}, <String, dynamic>{}]) {
      final (editor, doc) = framed(capabilities);
      expect((editor.renderOptions(doc)['printFrame'] as Map)['frame'], 'mount');
      expect(editor.printFrame.request(doc.edit), isNotNull);
      expect(PhoneDecks(editor).pages(PhoneDeck.print), contains(DeckPage.frame));
    }
  });
}
