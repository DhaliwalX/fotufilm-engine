/// Nothing is read by path in a browser.
Future<Future<void> Function()?> bringIn(String path,
        {required bool whole,
        required void Function(double? part) onPart,
        required bool Function() cancelled,
        required Future<double?> Function(String path) downloaded}) async =>
    null;
