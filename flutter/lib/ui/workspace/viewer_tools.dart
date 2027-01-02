// What the canvas tools draw over the photograph and take from the pointer: the crop frame, the
// selective tool's sampling, portrait mode's focus, the negative's clear-film sampling. Each tool lives in its own file;
// this is the one place that names them all.
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/widgets.dart';

import '../../model/editor.dart';
import 'crop_overlay.dart';
import 'film_base_sampler.dart';
import 'frame_boundary_overlay.dart';
import 'meter_region_overlay.dart';
import 'portrait_focus.dart';
import 'print_balance_sampler.dart';
import 'selective_sampling.dart';

/// The overlays for what the editor is doing now, over `photo` (the picture's rectangle in the
/// viewer). They sit above the picture and take the pointer where they need it.
List<Widget> viewerToolOverlays(EditorModel editor, Rect photo) => [
      if (editor.selective.sampling)
        Positioned.fill(child: SamplingOverlay(editor: editor, photo: photo)),
      if (editor.portrait.focusing)
        Positioned.fill(child: PortraitFocusOverlay(editor: editor, photo: photo)),
      if (editor.portrait.preparing case final String model)
        Positioned.fromRect(rect: photo, child: PortraitPreparingCard(editor: editor, model: model)),
      if (editor.negatives.sampling && editor.negatives.negative != null)
        Positioned.fromRect(rect: photo, child: FilmBaseSampler(editor: editor)),
      if (editor.printTiming.pickingBalance)
        Positioned.fromRect(rect: photo, child: PrintBalanceSampler(editor: editor)),
      if (editor.printTiming.selectingMeterRegion)
        Positioned.fromRect(rect: photo, child: MeterRegionOverlay(editor: editor)),
      if (kDebugMode && editor.frameDebug.showing && (editor.active?.shownUncropped ?? false))
        Positioned.fromRect(rect: photo, child: FrameBoundaryOverlay(editor: editor)),
      ...cropOverlays(editor, photo),
    ];
