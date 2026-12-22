// Which pointers a control answers.
import 'package:flutter/gestures.dart';

/// What presses and drags: all but two fingers on a trackpad, which scroll. Flutter offers their
/// scroll to every drag under them, so a control that is dragged names these as its
/// `supportedDevices` or a scroll across it changes it.
const pressDevices = {
  PointerDeviceKind.mouse,
  ...fingerDevices,
};

/// Pointers whose press may be the start of a scroll.
const fingerDevices = {
  PointerDeviceKind.touch,
  PointerDeviceKind.stylus,
  PointerDeviceKind.invertedStylus,
  PointerDeviceKind.unknown,
};
