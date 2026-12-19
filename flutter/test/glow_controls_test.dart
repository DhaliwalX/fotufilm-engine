import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/model/catalogue.dart';

void main() {
  const stock = <String, dynamic>{
    'available': ['emulsionGlow', 'lensSoftness', 'outputSoftness', 'halation'],
    'defaultMedium': 'screen',
    'profile': {
      'media': {
        'screen': {'outputSoftness': false},
        'lab-scan': {'outputSoftness': true},
      },
    },
  };
  Json control(String field, String section) => {'field': field, 'section': section};
  bool offered(String field, String section, Json edit, {required bool vogel}) =>
      Catalogue.profileControlAvailable(control(field, section), edit, stock, vogel: vogel);

  test('the glow controls are offered only while Vogel renders', () {
    for (final field in const ['emulsionGlow', 'lensSoftness']) {
      expect(offered(field, 'filmHalation', const {}, vogel: true), isTrue);
      expect(offered(field, 'filmHalation', const {}, vogel: false), isFalse);
    }
    // Halation itself belongs to both renderers.
    expect(offered('halation', 'filmHalation', const {}, vogel: false), isTrue);
  });

  test('output softness is offered on a medium that blurs, while Vogel renders', () {
    const scan = <String, dynamic>{'medium': 'lab-scan'};
    expect(offered('outputSoftness', 'printPaper', scan, vogel: true), isTrue);
    expect(offered('outputSoftness', 'printPaper', scan, vogel: false), isFalse);
    // Digital Reference adds no blur of its own.
    expect(offered('outputSoftness', 'printPaper', const {}, vogel: true), isFalse);
  });

  test('a saved edit keeps its glow settings in the request whichever renderer is chosen', () {
    // The request leaves the renderer out, so a value set under Vogel is not dropped.
    final glow = control('emulsionGlow', 'filmHalation');
    expect(Catalogue.profileControlAvailable(glow, const {}, stock), isTrue);
  });
}
