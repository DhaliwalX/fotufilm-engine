import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/model/lens.dart';
import 'package:fotufilm_flutter/ui/kit/fuzzy.dart';

void main() {
  const lenses = [
    'None',
    'Canon EF 50mm f/1.8 STM',
    'Nikon AF Micro-Nikkor 60mm f/2.8D',
    'Nikon AF Nikkor 50mm f/1.8D',
    'Nikon AF-S Micro Nikkor 60mm f/2.8G ED',
    'Nikon AF-S Nikkor 600mm f/4G ED VR',
    'Nikon AF-S Nikkor 24-70mm f/2.8G ED',
    'Sigma 60mm f/2.8 DN',
    'Olympus M.Zuiko Digital ED 60mm f/2.8 Macro',
    'Leica APO-Summicron-M 1:2/50 Asph.',
  ];
  final names = FuzzyNames(lenses);
  List<String> found(String query) => [for (final i in names.matching(query)) lenses[i]];

  test('a lens is found by roughly its name', () {
    const micro = 'Nikon AF-S Micro Nikkor 60mm f/2.8G ED';
    // Nikon says Micro, and no name says lens.
    expect(found('nikon 60mm f/2.8 g macro lens'), [micro]);
    expect(found('NIKON 60 mm f2.8g'), [micro]);
    expect(found('60.0 mm f/2.8 micro afs'), [micro]);
    expect(found('nikkon mirco 60 2.8g'), [micro]);
    expect(found('sumicron 50'), ['Leica APO-Summicron-M 1:2/50 Asph.']);
  });

  test('the closest come first, and only those that hold as much of what is typed', () {
    // Macro in its name before a near spelling of it.
    expect(found('macro 60').first, 'Olympus M.Zuiko Digital ED 60mm f/2.8 Macro');
    expect(found('macro 60'), hasLength(3));
    // 60mm before 600mm, and 50mm not at all.
    expect(found('nikon 60'), [
      'Nikon AF Micro-Nikkor 60mm f/2.8D',
      'Nikon AF-S Micro Nikkor 60mm f/2.8G ED',
      'Nikon AF-S Nikkor 600mm f/4G ED VR',
    ]);
    expect(found('nikon 50 1.8'), ['Nikon AF Nikkor 50mm f/1.8D']);
  });

  test('a number that is in no name finds nothing, nor does another word', () {
    expect(found('nikon 85mm'), isEmpty);
    expect(found('hasselblad'), isEmpty);
    expect(found(' / '), lenses);
  });

  test('a profile is listed by its maker once, with a smaller sensor\'s crop', () {
    expect(lensName({'maker': 'Nikon', 'model': 'Nikon AF Nikkor 50mm f/1.8D'}),
        'Nikon AF Nikkor 50mm f/1.8D');
    expect(lensName({'maker': 'Canon', 'model': 'EF 50mm f/1.4 USM'}), 'Canon EF 50mm f/1.4 USM');
    expect([for (final c in [null, 1, .8, 1.523, 2]) lensCrop({'cropFactor': c})],
        [null, null, null, '1.5× crop', '2× crop']);
  });
}
