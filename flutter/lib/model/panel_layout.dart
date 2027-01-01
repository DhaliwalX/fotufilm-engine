// The panels either side of the picture, the sidebar of folders or films and the inspector: each as
// wide as it was left, kept between launches, and given back to the picture as the window narrows.
// Below 834 points the editor takes the phone's stacked layout: the film list and the inspector
// become docks under the picture, opened one at a time from the rail.
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import '../ui/theme/metrics.dart';
import 'editor.dart';
import 'negative_document.dart' show isNegative;
import 'phone_decks.dart';

/// The widest window that takes the compact layout (`(max-width: 833px)`).
const compactMaxWidth = 833.0;

/// How much wider than tall a compact window is before its docks open beside the picture.
const sideAspect = 1.3;

/// The left side is the photo library's folders beside a scanned negative, and beside a photograph
/// the films, where they are kept there; in the compact layout it is the dock of either.
enum PanelSide { library, inspector }

/// A side's initial, least and greatest width.
({double initial, double min, double max}) panelBounds(PanelSide side) => switch (side) {
      PanelSide.library => (
          initial: Metrics.foldersWidth,
          min: Metrics.foldersMin,
          max: Metrics.foldersMax,
        ),
      PanelSide.inspector => (
          initial: Metrics.inspectorWidth,
          min: Metrics.inspectorMin,
          max: Metrics.inspectorMax,
        ),
    };

/// `width` for `side`, inside its own bounds and leaving the picture its room beside `other`, the
/// other panel's width, in a window `window` across. A panel keeps its least width even in a
/// window too narrow for all three.
double clampedWidth(PanelSide side, double? width, double other, double? window) {
  final b = panelBounds(side);
  final room = window != null && window.isFinite ? window - other - Metrics.pictureMin : b.max;
  final asked = width != null && width.isFinite ? width : b.min;
  return math.max(b.min, math.min(b.max, math.min(room, asked))).roundToDouble();
}

/// The widths shown for the widths asked for: a narrow window takes room back for the picture
/// from the inspector first, then the folders.
({double library, double inspector}) shownWidths(
    ({double library, double inspector}) preferred, double? window) {
  final inspector = clampedWidth(PanelSide.inspector, preferred.inspector, preferred.library, window);
  final library = clampedWidth(PanelSide.library, preferred.library, inspector, window);
  return (library: library, inspector: inspector);
}

/// The widths kept from the last visit, each inside its bounds; the defaults otherwise.
({double library, double inspector}) keptWidths(Object? kept) {
  double side(PanelSide s) {
    final b = panelBounds(s);
    final width = kept is Map ? kept[s.name] : null;
    return width is num && width.isFinite ? width.toDouble().clamp(b.min, b.max) : b.initial;
  }

  return (library: side(PanelSide.library), inspector: side(PanelSide.inspector));
}

class PanelLayout extends ChangeNotifier {
  PanelLayout(this.editor) : preferred = keptWidths(editor.settings.get('panelWidths'));
  final EditorModel editor;

  /// The phone's editing groups and the one open (phone_decks.dart).
  late final decks = PhoneDecks(editor);

  /// Where the widths are kept, apart from the settings so Reset All Settings leaves them.
  static const key = 'panelWidths';

  /// The widths asked for, which a window too narrow for them only hides until it widens again.
  ({double library, double inspector}) preferred;

  /// The window's width, as the workspace last laid it out.
  double? window;

  bool compact = false;

  /// The compact docks' height as the grabber last left it; null takes the default for the window.
  double? dockHeight;

  /// The compact dock's grabber dragged to `height`; `max` is what leaves the picture its room.
  void dragDock(double height, double max) {
    dockHeight = height.clamp(Metrics.compactDockMin * .5, math.max(Metrics.compactDockMin, max));
    notifyListeners();
  }

  /// The grabber let go: a dock pulled down well below its least height, or flung down, closes
  /// and comes back at the height it had before; flung up, it takes all the room it may.
  void releaseDock(double velocity, {required double before}) {
    final height = dockHeight;
    if (velocity > 700 || (height != null && height < Metrics.compactDockMin * .6)) {
      dockHeight = before;
      if (editor.filmOpen) editor.toggleFilm();
      if (editor.inspectorOpen) editor.toggleInspector();
    } else if (velocity < -700) {
      dockHeight = double.infinity;
    }
    notifyListeners();
  }

  /// The widths on show; without the sidebar the inspector has their room.
  ({double library, double inspector}) get widths => editor.sidebarShown
      ? shownWidths(preferred, window)
      : (
          library: 0,
          inspector: clampedWidth(PanelSide.inspector, preferred.inspector, 0, window),
        );

  /// In the compact layout, whether the docks open beside the picture rather than under it: a
  /// phone held sideways, too short for a dock under the picture.
  bool side = false;

  /// Whether the inspector was open before the window narrowed into the compact layout.
  bool _inspected = true;

  /// The workspace's size changed: a window narrowed into the compact layout closes both docks,
  /// and widened again it has its inspector back.
  void layOut(double width, [double? height]) {
    window = width;
    final next = width <= compactMaxWidth;
    final beside = next && height != null && width > height * sideAspect;
    if (beside != side) {
      side = beside;
      if (next == compact) return notifyListeners();
    }
    if (next == compact) return;
    compact = next;
    if (compact) _inspected = editor.inspectorOpen;
    if (editor.filmOpen) editor.toggleFilm();
    if (editor.inspectorOpen != (!compact && _inspected)) editor.toggleInspector();
    notifyListeners();
  }

  /// Sets `side`'s width as far as the window allows; `keep` remembers both for the next visit,
  /// as a drag's end does.
  void setWidth(PanelSide side, double width, {bool keep = false}) {
    final shown = widths;
    final other = side == PanelSide.library ? shown.inspector : shown.library;
    final next = clampedWidth(side, width, other, window);
    preferred = side == PanelSide.library
        ? (library: next, inspector: preferred.inspector)
        : (library: preferred.library, inspector: next);
    if (keep) keepWidths();
    notifyListeners();
  }

  void keepWidths() =>
      editor.settings.set(key, {'library': preferred.library, 'inspector': preferred.inspector});

  /// A panel chosen from the rail: in the compact layout the Film panel is the film list's dock,
  /// and the other panels the inspector's.
  void choosePanel(Panel panel) {
    editor.endEdit();
    if (!compact) return editor.setPanel(panel);
    final films = panel == Panel.film;
    editor.setPanel(panel);
    if (films && editor.inspectorOpen) editor.toggleInspector();
    if (editor.filmOpen != films) editor.toggleFilm();
  }

  /// Lists the films and presets, or puts them away: under the Film & Lab stage's card, in the
  /// sidebar, or in the compact layout's dock. For a scanned negative it is the folders beside it.
  /// While every panel is away it brings them back, this one open.
  void toggleFilms() {
    if (editor.panelsHidden) {
      editor.setPanelsHidden(false);
      if (compact ? railShowing(Panel.film) : editor.filmsShown || editor.foldersShown) return;
    }
    if (compact) return railPressed(Panel.film);
    editor.endEdit();
    if (isNegative(editor.edit)) return editor.toggleSidebar();
    if (editor.active == null) return;
    if (editor.filmsBeside) return editor.toggleSidebar();
    final shown = editor.filmsShown;
    if (!shown) editor.setPanel(Panel.film);
    if (editor.filmOpen == shown) editor.toggleFilm();
  }

  /// The compact rail's dock showing: the film list or the Film settings for the Film button, the
  /// inspector for the others.
  bool railShowing(Panel panel) =>
      (panel == Panel.film && editor.filmOpen) ||
      (!editor.filmOpen && editor.inspectorOpen && editor.panel == panel);

  /// A rail button opens its panel's dock, or closes it when it is already open.
  void railPressed(Panel panel) {
    if (!compact) return choosePanel(panel);
    if (!railShowing(panel)) return choosePanel(panel);
    dismiss(editor.filmOpen ? PanelSide.library : PanelSide.inspector);
  }

  /// A dock's close button.
  void dismiss(PanelSide side) {
    editor.endEdit();
    if (side == PanelSide.library && editor.filmOpen) editor.toggleFilm();
    if (side == PanelSide.inspector && editor.inspectorOpen) editor.toggleInspector();
  }

  /// The film list's Film settings button: the Film panel in the inspector's dock.
  void filmSettings() {
    editor.setPanel(Panel.film);
    if (editor.filmOpen) editor.toggleFilm();
    if (!editor.inspectorOpen) editor.toggleInspector();
  }

  /// Show or hide the inspector; in the compact layout the film dock gives way. While every panel
  /// is away it brings them back, the inspector open.
  void toggleInspector() {
    final hidden = editor.panelsHidden;
    editor.setPanelsHidden(false);
    if (!hidden || !editor.inspectorOpen) editor.toggleInspector();
    if (compact && editor.filmOpen) editor.toggleFilm();
  }
}
