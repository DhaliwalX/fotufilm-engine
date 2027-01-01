// The library's folders beside a scanned negative, or in the compact layout's dock: the folder of
// the negative on show is marked, a folder of negatives opens its roll in the editor, and the rest
// is shown in the library.
import 'package:flutter/widgets.dart';

import '../../../model/editor.dart';
import '../../../model/library_model.dart';
import 'library_folders.dart';

class NegativeFoldersPanel extends StatefulWidget {
  const NegativeFoldersPanel({super.key, required this.editor});
  final EditorModel editor;

  @override
  State<NegativeFoldersPanel> createState() => _NegativeFoldersPanelState();
}

class _NegativeFoldersPanelState extends State<NegativeFoldersPanel> {
  PhotoLibrary get library => widget.editor.library;

  @override
  void initState() {
    super.initState();
    library.ensureLoaded();
    library.addListener(_changed);
  }

  @override
  void didUpdateWidget(NegativeFoldersPanel old) {
    super.didUpdateWidget(old);
    if (!identical(old.editor.library, library)) {
      old.editor.library.removeListener(_changed);
      library.ensureLoaded();
      library.addListener(_changed);
    }
  }

  @override
  void dispose() {
    library.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  static const LibraryScope _none = (folderId: '', path: '');

  /// The folder the negative on show is in, if the library has it.
  LibraryScope _activeScope() {
    final activePath = widget.editor.active?.path;
    if (activePath == null) return _none;
    LibraryFolder? best;
    for (final f in library.folders) {
      if (activePath.startsWith('${f.path}/') &&
          (best == null || f.path.length > best.path.length)) {
        best = f;
      }
    }
    if (best == null) return _none;
    final rel = activePath.substring(best.path.length + 1);
    final slash = rel.lastIndexOf('/');
    final dir = slash < 0 ? '' : rel.substring(0, slash);
    return (folderId: best.id, path: dir);
  }

  void _select(LibraryScope scope) {
    if (scope == _activeScope()) return;
    final folder = library.folderById(scope.folderId);
    if (folder == null || !folder.negative) return library.show(scope);
    // The folder's own frames, or without any those of the folders in it.
    final direct = [for (final p in folder.photos) if (p.directory == scope.path) p];
    final roll = sortedPhotos([if (direct.isEmpty) folder.photos else direct], library.records, 'name');
    final frames =
        direct.isEmpty ? filteredPhotos(roll, library.records, path: scope.path) : roll;
    frames.isEmpty ? library.show(scope) : library.openPhotos([frames.first]);
  }

  @override
  Widget build(BuildContext context) => LibraryFolders(
        library: library,
        scope: _activeScope(),
        onSelect: _select,
        imports: () => libraryImports(widget.editor, library.show),
        inEditor: true,
      );
}
