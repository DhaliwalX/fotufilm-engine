// A file read ahead of the engine, to say how far it has come from a slow disk: on the desktop
// through dart:io. A browser hands the engine a file's bytes instead.
export 'file_arrival_web.dart' if (dart.library.io) 'file_arrival_io.dart';
