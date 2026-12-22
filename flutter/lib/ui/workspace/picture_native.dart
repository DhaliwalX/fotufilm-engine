// The native presenter's layer as a platform view: a `CAMetalLayer` on macOS, and a view the
// window draws on Android.
import 'dart:io' show Platform;

import 'package:flutter/rendering.dart' show PlatformViewHitTestBehavior;
import 'package:flutter/services.dart' show AndroidViewController, PlatformViewsService, StandardMessageCodec;
import 'package:flutter/widgets.dart';

import '../../engine/presenter.dart';

Widget buildPresentedLayer(String layer) => Platform.isAndroid
    ? PlatformViewLink(
        key: ValueKey(layer),
        viewType: NativePresenter.viewType,
        surfaceFactory: (context, controller) => AndroidViewSurface(
          controller: controller as AndroidViewController,
          gestureRecognizers: const {},
          hitTestBehavior: PlatformViewHitTestBehavior.transparent,
        ),
        onCreatePlatformView: (params) => PlatformViewsService.initHybridAndroidView(
          id: params.id,
          viewType: params.viewType,
          layoutDirection: TextDirection.ltr,
          creationParams: {'layer': layer},
          creationParamsCodec: const StandardMessageCodec(),
        )
          ..addOnPlatformViewCreatedListener(params.onPlatformViewCreated)
          ..create(),
      )
    : AppKitView(
        key: ValueKey(layer),
        viewType: NativePresenter.viewType,
        creationParams: {'layer': layer},
        creationParamsCodec: const StandardMessageCodec(),
        hitTestBehavior: PlatformViewHitTestBehavior.transparent,
      );
