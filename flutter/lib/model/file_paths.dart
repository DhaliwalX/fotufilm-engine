// How the editor writes a file's path: with `/` between its folders on every platform. Windows'
// panels, drops and command lines answer `\`, which no file name there can hold, and Windows
// opens a path written either way; so paths are rewritten where they arrive and read the same
// from then on.
import 'package:flutter/foundation.dart';

/// `path` as the system gave it, written the editor's way.
String editorPath(String path) => !kIsWeb && defaultTargetPlatform == TargetPlatform.windows
    ? path.replaceAll(r'\', '/')
    : path;
