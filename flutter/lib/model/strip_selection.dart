// The photos chosen in the strip below the canvas, which Export writes and, for the open ones
// among them, Paste Settings and presets apply to. A click shows a photo and chooses it alone;
// Shift-click and ⌘-click choose more without changing the one shown or opening a waiting one,
// as the library grid's clicks do. The shown photo is always among them.
import 'editor.dart';

/// Chosen keys and the one a Shift-click spans from.
class Selection<T> {
  Selection(Iterable<T> selected, this.anchor) : selected = Set.unmodifiable(selected);
  Selection.start(T? shown) : this([?shown], shown);
  final Set<T> selected;
  final T? anchor;
}

/// The selection after pressing `key` among `keys`, with `range` (Shift) or `toggle` (⌘).
Selection<T> nextSelection<T>(List<T> keys, Selection<T> current, T key,
    {bool range = false, bool toggle = false}) {
  final anchor = current.anchor;
  if (range && anchor != null) {
    final from = keys.indexOf(anchor), to = keys.indexOf(key);
    if (from >= 0 && to >= 0) {
      final span = keys.sublist(from < to ? from : to, (from < to ? to : from) + 1);
      return Selection(toggle ? {...current.selected, ...span} : span, anchor);
    }
  }
  if (toggle) {
    final next = {...current.selected};
    if (!next.remove(key)) next.add(key);
    return Selection(next, key);
  }
  return Selection({key}, key);
}

/// The keys chosen among `keys`: the shown one and the others still open.
Set<T> chosenKeys<T>(List<T> keys, T? shown, Selection<T> selection) => {
      for (final k in keys)
        if (selection.selected.contains(k) || k == shown) k,
    };

/// The selection after a modified press on `key`; a plain press starts again from the shown one.
Selection<T> pressedStrip<T>(List<T> keys, T? shown, Selection<T> selection, T key,
    {bool range = false, bool toggle = false}) {
  if (!range && !toggle) return Selection.start(null);
  final current = Selection(chosenKeys(keys, shown, selection), selection.anchor ?? shown);
  final next = nextSelection(keys, current, key, range: range, toggle: toggle);
  // The photo shown stays chosen: ⌘-click on it leaves the selection as it was.
  if (shown != null && !next.selected.contains(shown)) return current;
  return next;
}

/// The strip's selection of its photos, by their paths: the open ones, and the waiting ones, which
/// are chosen without being opened.
class StripSelection {
  StripSelection(this.editor);
  final EditorModel editor;

  Selection<String> _selection = Selection.start(null);

  /// The photos the strip shows: those in the shown photo's folder, in its order.
  List<StripItem> get _shown => editor.strip.items;

  /// The chosen photos, in the strip's order; the shown one alone unless more were chosen.
  List<StripItem> get chosenItems {
    final shown = _shown;
    final keys = chosenKeys([for (final i in shown) i.path], editor.active?.path, _current);
    return [for (final i in shown) if (keys.contains(i.path)) i];
  }

  /// The open photographs among the chosen photos, which Paste Settings and presets apply to.
  List<PhotoDocument> get chosen => [for (final i in chosenItems) ?i.doc];

  /// Whether `doc` is chosen with others (the strip rings it).
  bool isChosen(PhotoDocument doc) => isChosenPath(doc.path);

  /// Whether the photo at `path`, open or waiting, is chosen with others.
  bool isChosenPath(String path) {
    final chosen = chosenItems;
    return chosen.length > 1 && chosen.any((i) => i.path == path);
  }

  /// Showing another photo by any way but a modified click chooses it alone.
  Selection<String> get _current {
    final shown = editor.active?.path;
    if (shown != null && !_selection.selected.contains(shown)) {
      _selection = Selection.start(shown);
    }
    return _selection;
  }

  /// A click on an open photo of the strip: Shift spans, ⌘ toggles, a plain click shows it.
  void press(PhotoDocument doc, {bool range = false, bool toggle = false}) {
    if (editor.exporting) return;
    _choose(doc.path, range: range, toggle: toggle);
    if (!range && !toggle) {
      editor.selectDocument(editor.documents.indexOf(doc));
      _selection = Selection.start(doc.path);
    }
    editor.notify();
  }

  /// A Shift-click or ⌘-click on a waiting photo: chosen as an open one is, and left waiting.
  void pressWaiting(StripItem item, {bool range = false, bool toggle = false}) {
    if (editor.exporting || !(range || toggle)) return;
    _choose(item.path, range: range, toggle: toggle);
    editor.notify();
  }

  void _choose(String path, {required bool range, required bool toggle}) {
    _selection = pressedStrip([for (final i in _shown) i.path], editor.active?.path, _current, path,
        range: range, toggle: toggle);
  }

  /// ⌘A: every photo the strip shows.
  void selectAll() {
    final shown = _shown;
    if (shown.length < 2) return;
    _selection = Selection([for (final i in shown) i.path], editor.active?.path);
    editor.notify();
  }

  /// Esc: the shown photo alone.
  void clear() {
    if (_selection.selected.length <= 1) return;
    _selection = Selection.start(editor.active?.path);
    editor.notify();
  }
}
