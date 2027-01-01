// Copy Settings and Paste Settings on the photos picked in the library, from its bar, its context
// menu and the Edit menu. Neither opens the photos.
import 'package:flutter/widgets.dart';

import '../../../model/editor.dart';
import '../../../model/library_model.dart';
import '../../kit/kit.dart';
import '../editing_dialogs.dart';
import 'library_dialogs.dart';

/// Copy Settings…: the sections chosen of `photo`'s own edit.
Future<void> copyLibrarySettings(
    BuildContext context, EditorModel editor, LibraryPhoto photo) async {
  final edit = await editor.library.editOf(photo);
  // The library was left, or a dialog opened, while the photo was read.
  if (edit == null || !context.mounted || !editor.library.open || openModals.value > 0) return;
  showCopySettingsDialog(context, editor, from: edit);
}

/// Paste Settings onto `photos`. One that is not open has no Undo to take it back with, so edits
/// it would replace are asked about.
void pasteLibrarySettings(BuildContext context, EditorModel editor, List<LibraryPhoto> photos) {
  final library = editor.library;
  final open = {for (final doc in editor.documents) doc.path};
  final stills = [for (final p in photos) if (p.kind != 'video') p];
  final edited = [
    for (final p in stills)
      if (!open.contains(p.file) && library.records[p.key]?['edit'] == true) p,
  ];
  if (edited.isEmpty) {
    library.pasteSettings(stills);
    return;
  }
  final one = edited.length == 1;
  showConfirmDialog(
    context,
    title: 'Paste settings onto ${stills.length == 1 ? '“${stills.single.name}”' : '${stills.length} photos'}?',
    body: '${one ? '“${edited.single.name}” has' : '${edited.length} of them have'} edits already. '
        'The settings pasted replace theirs, and this can’t be undone.',
    action: 'Paste',
    onConfirm: () => library.pasteSettings(stills),
  );
}
