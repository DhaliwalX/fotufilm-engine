// What the library's photos can be chosen by: RAW files, and how each was taken as its file says.
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/model/capture.dart';
import 'package:fotufilm_flutter/model/library_model.dart';
import 'package:fotufilm_flutter/model/photo_captures.dart';
import 'package:fotufilm_flutter/model/photo_info.dart';
import 'package:fotufilm_flutter/model/settings.dart';

LibraryPhoto photo(String path, {int modified = 0, String folder = 'f'}) =>
    LibraryPhoto(folderId: folder, root: '/r', path: path, size: 1, modified: modified);

PhotoInfo taken(String model, {double? iso, String? lens}) =>
    PhotoInfo(capture: CaptureInfo(model: model, iso: iso, lens: lens));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('what a camera sets falls in one range of its own', () {
    String value(CaptureFacet facet, CaptureInfo capture) => captureValues(capture)[facet.index];
    expect(captureValues(null), List.filled(6, notRecorded));
    for (final (iso, range) in [(100, 0), (125, 1), (400, 1), (1600, 2), (6400, 3), (8000, 4)]) {
      expect(value(CaptureFacet.iso, CaptureInfo(iso: iso.toDouble())), CaptureFacet.iso.ranges[range]);
    }
    for (final (f, range) in [(1.4, 0), (1.78, 0), (2.0, 1), (2.8, 1), (3.2, 2), (5.6, 2), (6.3, 3), (11.0, 3), (13.0, 4)]) {
      expect(value(CaptureFacet.aperture, CaptureInfo(fNumber: f)), CaptureFacet.aperture.ranges[range]);
    }
    for (final (t, range) in [
      (30.0, 0), (1.0, 0), (.5, 1), (1 / 30, 1), (1 / 40, 2), (1 / 250, 2), (1 / 320, 3), (1 / 1000, 3), (1 / 1250, 4), (1 / 8000, 4), //
    ]) {
      expect(value(CaptureFacet.shutter, CaptureInfo(exposureTime: t)), CaptureFacet.shutter.ranges[range]);
    }
    // A phone's 6.9 mm is read as the 24 mm it frames like.
    expect(value(CaptureFacet.focalLength, const CaptureInfo(focalLength: 6.9, focalLength35: 24)), '24–35 mm');
    expect(value(CaptureFacet.focalLength, const CaptureInfo(focalLength: 85)), '71–135 mm');
    expect(value(CaptureFacet.iso, const CaptureInfo(iso: 0)), notRecorded);
  });

  test('photos are read once, counted and chosen by what they say, and kept', () async {
    final settings = AppSettings.memory();
    final read = <String>[];
    Future<PhotoInfo?> info(LibraryPhoto p) async {
      read.add(p.path);
      return switch (p.path) {
        'a.nef' => taken('NIKON Z5_2', iso: 400, lens: 'NIKKOR Z 35mm'),
        'b.arw' => taken('ILCE-7CM2', iso: 100),
        'c.jpg' => taken('NIKON Z5_2', iso: 3200),
        'gone.jpg' => null,
        _ => const PhotoInfo(),
      };
    }

    final photos = [for (final n in ['a.nef', 'b.arw', 'c.jpg', 'scan.tif', 'gone.jpg', 'd.mov']) photo(n)];
    final captures = PhotoCaptures(settings, info);
    expect(captures.of(photos.first), isNull);
    // A movie is never asked.
    expect(captures.of(photos.last), List.filled(6, notRecorded));
    captures
      ..want(photos)
      ..want(photos);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(read, unorderedEquals(['a.nef', 'b.arw', 'c.jpg', 'scan.tif', 'gone.jpg']));

    expect(captures.counts(CaptureFacet.camera, photos),
        [('NIKON Z5_2', 2), ('ILCE-7CM2', 1), (notRecorded, 3)]);
    expect(captures.counts(CaptureFacet.iso, photos, {'Over ISO 6400'}), [
      ('ISO 100 or lower', 1), ('ISO 101–400', 1), ('ISO 1601–6400', 1), ('Over ISO 6400', 0), //
      (notRecorded, 3),
    ]);

    List<String> shown(LibraryFilters filters) => [
          for (final p in filteredPhotos(photos, const {}, filters: filters, taken: captures.chosen))
            p.path,
        ];
    expect(shown(const LibraryFilters(rawOnly: true)), ['a.nef', 'b.arw']);
    final nikon = const LibraryFilters().toggled(CaptureFacet.camera, 'NIKON Z5_2');
    expect(shown(nikon), ['a.nef', 'c.jpg']);
    expect(shown(nikon.but(rawOnly: true)), ['a.nef']);
    expect(shown(nikon.toggled(CaptureFacet.camera, 'ILCE-7CM2')), ['a.nef', 'b.arw', 'c.jpg']);
    expect(shown(nikon.toggled(CaptureFacet.iso, 'ISO 1601–6400')), ['c.jpg']);
    expect(nikon.toggled(CaptureFacet.camera, 'NIKON Z5_2').chosen, false);

    // The next time the app opens only what changed, or could not be read, is read.
    read.clear();
    final later = PhotoCaptures(settings, info);
    expect(later.of(photos.first)?.first, 'NIKON Z5_2');
    later.want([...photos, photo('c.jpg', modified: 5)]);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(read, unorderedEquals(['gone.jpg', 'c.jpg']));
    later.forgetFolder('f');
    expect(PhotoCaptures(settings, info).of(photos.first), isNull);
  });

  test('a few files are read at a time', () async {
    final waiting = <Completer<PhotoInfo?>>[];
    final captures = PhotoCaptures(AppSettings.memory(), (_) {
      waiting.add(Completer());
      return waiting.last.future;
    })
      ..want([for (var i = 0; i < 20; i++) photo('$i.jpg')]);
    expect(waiting, hasLength(4));
    waiting.first.complete(null);
    await Future<void>.delayed(Duration.zero);
    expect(waiting, hasLength(5));
    captures.dispose();
  });
}
