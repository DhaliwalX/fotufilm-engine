import 'dart:ui';

import 'package:flutter_test/flutter_test.dart';
import 'package:fotufilm_flutter/model/view.dart';

void main() {
  test('photoRect and visibleRegion snap to exact physical pixels across DPRs', () {
    for (final dpr in [1.0, 2.0, 3.0]) {
      final view = ViewState()
        ..viewer = const Size(941, 713)
        ..devicePixelRatio = dpr;
      const photo = Size(6000, 4001);
      final rect = view.photoRect(photo);

      for (final v in [rect.left, rect.top, rect.width, rect.height]) {
        final px = v * dpr;
        expect((px - px.round()).abs(), lessThan(1e-6),
            reason: 'Expected $v at DPR $dpr to land on exact physical pixel ($px)');
      }

      // Size must match SceneGeometry outward rounding for maxEdge = max(wPx, hPx).
      final (wPx, hPx) = view.pixelSize(photo);
      expect((rect.width * dpr).round(), wPx);
      expect((rect.height * dpr).round(), hPx);
      final limit = wPx > hPx ? wPx : hPx;
      final expectedH = (photo.height * (limit / photo.width) - 1e-6).ceil();
      expect(hPx, expectedH);
    }
  });

  test('100% zoom renders true 1:1 physical pixels on 2x and 3x Retina displays', () {
    for (final dpr in [1.0, 2.0, 3.0]) {
      final view = ViewState()
        ..viewer = const Size(900, 700)
        ..devicePixelRatio = dpr;
      const photo = Size(6000, 4000);

      view.zoomAround(photo, 1.0, view.viewer.center(Offset.zero));
      expect(view.zoom, 1.0);
      expect(view.displayZoom(photo), 1.0);
      expect(view.scale(photo), closeTo(1.0 / dpr, 1e-9));

      final rect = view.photoRect(photo);
      expect((rect.width * dpr).round(), 6000);
      expect((rect.height * dpr).round(), 4000);

      final vis = view.visibleRegion(photo);
      for (final v in [vis.left, vis.top, vis.width, vis.height]) {
        final px = v * dpr;
        expect((px - px.round()).abs(), lessThan(1e-6));
      }
    }
  });

  test('200% zoom maps 1 photo pixel to exact 2x2 physical screen pixels on Retina', () {
    final view = ViewState()
      ..viewer = const Size(900, 700)
      ..devicePixelRatio = 2.0;
    const photo = Size(4000, 3000);

    view.zoomAround(photo, 2.0, view.viewer.center(Offset.zero));
    expect(view.displayZoom(photo), 2.0);
    expect(view.scale(photo), closeTo(1.0, 1e-9));

    final rect = view.photoRect(photo);
    expect((rect.width * 2.0).round(), 8000);
    expect((rect.height * 2.0).round(), 6000);
  });
}
