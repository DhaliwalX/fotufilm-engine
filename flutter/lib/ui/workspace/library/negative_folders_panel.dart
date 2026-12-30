// The left sidebar in negative scanning mode: shows the library's directories just like the
// gallery view, without film rows or presets. Selecting a folder or subfolder opens its roll in
// the editor directly; selecting All Photos returns to the gallery.
import 'package:flutter/widgets.dart';

import '../../../model/editor.dart';
import '../../../model/library_files.dart';
import '../../../model/library_model.dart';
import '../../theme/theme.dart';
import '../panel_layout.dart';
import 'library_dialogs.dart';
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

  /// Resolves the library folder & subfolder containing the currently open negative, if any.
  LibraryScope _activeScope() {
    final activePath = widget.editor.active?.path;
    if (activePath == null) return (folderId: '', path: '');
    LibraryFolder? best;
    for (final f in library.folders) {
      if (activePath.startsWith('${f.path}/') &&
          (best == null || f.path.length > best.path.length)) {
        best = f;
      }
    }
    if (best == null) return (folderId: '', path: '');
    final rel = activePath.substring(best.path.length + 1);
    final slash = rel.lastIndexOf('/');
    final dir = slash < 0 ? '' : rel.substring(0, slash);
    return (folderId: best.id, path: dir);
  }

  Future<void> _select(LibraryScope scope) async {
    if (scope.folderId == allFolders) {
      library.setOpen(true);
      return;
    }
    final current = _activeScope();
    if (scope.folderId == current.folderId && scope.path == current.path) return;
    final folder = library.folderById(scope.folderId);
    if (folder == null) return;
    final direct = [for (final p in folder.photos) if (p.directory == scope.path) p];
    final candidates = direct.isNotEmpty
        ? sortedPhotos([direct], library.records, 'name')
        : filteredPhotos(
            sortedPhotos([folder.photos], library.records, 'name'),
            library.records,
            path: scope.path,
          );
    if (candidates.isNotEmpty) {
      await library.openPhotos([candidates.first]);
    } else {
      library.setOpen(true);
    }
  }

  Future<void> _addFolder({required bool negative}) async {
    final String? path;
    try {
      path = await chooseFolder();
    } catch (e) {
      library.showError(fileProblem(e));
      return;
    }
    if (path == null) return;
    library.addFolder(path, negative: negative);
  }

  void _confirmRemove(LibraryFolder folder) => showConfirmDialog(
        context,
        title: 'Remove “${folder.name}”?',
        body: 'Fotufilm forgets this folder with its ratings and saved edits. '
            'The files themselves are not changed.',
        action: 'Remove',
        onConfirm: () => library.removeFolder(folder.id),
      );

  void _confirmResetEdits(LibraryFolder folder, String path) {
    final name = path.isEmpty ? folder.name : path.split('/').last;
    showResetDirectoryEditsDialog(
      context,
      name: name,
      onConfirm: () => library.resetDirectoryEdits(folder.id, path: path),
    );
  }

  @override
  Widget build(BuildContext context) {
    final editor = widget.editor;
    if (!editor.filmOpen && !editor.layout.compact) {
      return ColoredBox(
        color: Palette.of(context).panel,
        child: Column(children: [
          Container(
            height: 39,
            alignment: Alignment.center,
            child: FilmSidebarToggle(editor: editor),
          ),
        ]),
      );
    }
    final folders = library.folders;
    final total = folders.fold<int>(0, (sum, f) => sum + f.photos.length);
    return LibraryFolders(
      folders: folders,
      scope: _activeScope(),
      places: [(id: allFolders, icon: 'library', name: 'All Photos', count: total)],
      onSelect: _select,
      onAdd: _addFolder,
      onRescan: library.scan,
      onRemove: _confirmRemove,
      onMarkNegative: (f, negative) => library.markNegative(f.id, negative),
      onResetEdits: _confirmResetEdits,
      headerTrailing: FilmSidebarToggle(editor: editor),
    );
  }
}
