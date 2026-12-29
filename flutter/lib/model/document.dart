// An open photograph: its engine handle, its edit history, and the pictures on show for it.
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'catalogue.dart';
import 'editor.dart' show PhotoFile;

/// Undo history, as web/src/editor-state.js `historyReducer` keeps it. Changes under one `group`
/// (a slider being dragged) make one step.
class History {
  History(this.present);
  final List<Json> past = [];
  Json present;
  final List<Json> future = [];
  String? group;
}

/// A frame the engine presented on a native layer, and the geometry it was developed for.
class PresentedFrame {
  const PresentedFrame({
    required this.id,
    required this.signature,
    required this.width,
    required this.height,
    this.region,
    this.displayRegion,
    this.scale,
  });

  final int id;

  /// The edit the frame shows, so a stale frame is not mistaken for the current one.
  final String signature;
  final int width, height;

  /// For a `detail` frame: the requested visible region (for cache matching), in the
  /// photograph's logical pixels at `scale`.
  final ui.Rect? region;

  /// Exact pixel-aligned region covered by the integer-cropped `detail` bitmap on screen.
  final ui.Rect? displayRegion;

  ui.Rect? get placedRegion => displayRegion ?? region;
  final double? scale;
}

class PhotoDocument {
  PhotoDocument({
    required this.path,
    required this.handle,
    required this.width,
    required this.height,
    required this.history,
    this.identity,
    this.file,
    this.raw = false,
    this.headroom = 1,
  });

  /// Where it was opened from; a rename in the library follows it.
  String path;
  final int handle;
  final int width, height;
  final String? identity;

  /// The file it was opened from, to read it again another way (`EditorModel.readAsNegative`).
  final PhotoFile? file;
  final bool raw;
  final History history;

  /// How far above white the photograph records light (the import's `hdr.headroom`); 1 for SDR.
  final double headroom;
  /// How the engine described the photograph as it opened (`hdr`, `original`, …).
  Json descriptor = const {};

  String get name => path.split('/').last;

  /// The camera's frame as a film format, where the file records it (the import's `sensor`).
  String? get sensorGauge => (descriptor['sensor'] as Map?)?['gauge'] as String?;
  Json get edit => history.present;

  /// What the import said of a scanned negative (`negative`): the films its base looks like and
  /// the light frames kept then. Null for a photograph.
  Json? negativeScan;

  /// The edit it had when it was last read the other way, as a photograph or as a scanned
  /// negative, to go back to.
  Json? otherReading;

  /// The undeveloped picture the import answered with: on show until the first develop, and the
  /// strip's picture.
  ui.Image? importPicture;

  /// The shown picture's last preview develop: what it asked the engine (sampling reads the scene
  /// through it) and the answer (a subject selection's `subjects`, a print frame's `framePlan`).
  Json? shownRequest;
  Json? shownAnswer;

  // ── Native layers ──────────────────────────────────────────────────────────────────────────
  PresentedFrame? preview;
  PresentedFrame? detail;

  /// The full-size picture the preview on show is of (and its framed size when a print frame is
  /// rendered around it), plus whether it is the crop tool's whole frame and the orientation the
  /// displayed buffer was rendered with, so the viewer lays out and springs what is actually on
  /// screen while a develop for a new crop, orientation or frame is on its way.
  ui.Size? shownSize;
  ui.Size? shownFramedSize;
  bool shownUncropped = false;
  int shownRotation = 0;
  bool shownFlip = false;

  /// Non-null while a newly oriented/resized native preview frame has been staged and awaits
  /// `PhotoCanvas.build` sending its exact rebased `(size, 2×2 transform)` for atomic handoff.
  int? pendingPreviewSyncFrame;

  // ── Encoded / raw RGBA fallback (a host without a native presenter) ─────────────────────────
  ui.Image? previewImage;
  Uint8List? previewRgba;
  int previewRgbaWidth = 0;
  int previewRgbaHeight = 0;
  ui.Image? originalImage;
  ui.Image? detailImage;
  ui.Rect? detailImageRegion;
  ui.Rect? detailImageDisplayRegion;
  double? detailImageScale;
  String? detailImageSignature;
  String? originalKey;
  String? previewSignature;
  int previewEdge = 0;

  // ── Temporary side-by-side Halide vs Vogel compare ───────────────────────────────────────
  ui.Image? compareHalideImage;
  ui.Image? compareVogelImage;
  String? compareSignature;
  int compareEdge = 0;
  double? compareHalideMs;
  double? compareVogelMs;
  ui.Image? compareHalideDetailImage;
  ui.Image? compareVogelDetailImage;
  String? compareDetailSignature;
  ui.Rect? compareDetailRegion;
  double? compareDetailScale;

  // ── Small pictures, developed in the background ────────────────────────────────────────────
  /// Each one stays on show until its successor for a newer edit arrives.
  final filmThumbnails = ThumbnailSet();
  final presetThumbnails = ThumbnailSet();

  /// The photograph printed on each output medium of its film, by medium id.
  final mediumThumbnails = ThumbnailSet();

  /// Releases background sidebar/inspector thumbnails (e.g. when switching to another document).
  void clearThumbnails() {
    filmThumbnails.clear();
    presetThumbnails.clear();
    mediumThumbnails.clear();
  }

  /// Releases references to GPU-backed `ui.Image` instances held by this document on close so
  /// Dart's finalizer reclaims native textures as soon as no widget paints them.
  void disposeImages() {
    importPicture = null;
    previewImage = null;
    originalImage = null;
    detailImage = null;
    detailImageRegion = null;
    detailImageDisplayRegion = null;
    detailImageScale = null;
    detailImageSignature = null;
    compareHalideImage = null;
    compareVogelImage = null;
    compareHalideDetailImage = null;
    compareVogelDetailImage = null;
    clearThumbnails();
  }
}

/// Pictures keyed by what they show, and which of them are current for `signature`.
class ThumbnailSet {
  final Map<String, ui.Image> images = {};
  final Set<String> fresh = {};
  String? signature;

  /// Starts a new generation: the old pictures stay until replaced.
  void renew(String next) {
    if (signature == next) return;
    signature = next;
    fresh.clear();
  }

  void put(String key, ui.Image image) {
    images[key] = image;
  }

  void clear() {
    images.clear();
    fresh.clear();
    signature = null;
  }

  ui.Image? operator [](String key) => images[key];
}
