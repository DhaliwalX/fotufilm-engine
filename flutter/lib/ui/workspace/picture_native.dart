// Native (macOS) photo presenter platform view (`CAMetalLayer` via AppKitView).
import 'package:flutter/rendering.dart' show PlatformViewHitTestBehavior;
import 'package:flutter/services.dart' show StandardMessageCodec;
import 'package:flutter/widgets.dart';

import '../../engine/presenter.dart';

Widget buildPresentedLayer(String layer) => AppKitView(
      key: ValueKey(layer),
      viewType: NativePresenter.viewType,
      creationParams: {'layer': layer},
      creationParamsCodec: const StandardMessageCodec(),
      hitTestBehavior: PlatformViewHitTestBehavior.transparent,
    );
