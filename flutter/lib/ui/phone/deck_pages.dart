// What each page of the phone's sheet holds: a section of the stage's panel, or the part of one a
// phone gives a page of its own. The sections are the desktop's own, so they behave the same.
import 'package:flutter/widgets.dart';

import '../../model/phone_decks.dart';
import '../inspector/controls.dart';
import '../inspector/crop_panel.dart';
import '../inspector/film_panel.dart';
import '../inspector/lens_filters.dart';
import '../inspector/lens_section.dart';
import '../inspector/light_panel.dart';
import '../inspector/negative_panel.dart';
import '../inspector/print_frame_section.dart';
import '../inspector/print_panel.dart';
import '../inspector/roll_panel.dart';
import '../inspector/selective_panel.dart';
import '../inspector/tone_curve_chart.dart';
import '../kit/kit.dart';
import 'phone_films.dart';
import 'phone_media.dart';

List<Widget> deckPage(DeckPage page, InspectorControls c) => switch (page) {
      DeckPage.exposure => [lightSection(c)],
      DeckPage.balance => [whiteBalanceSection(c)],
      DeckPage.color => [colorSection(c)],
      DeckPage.grade => [gradeSection(c)],
      DeckPage.filters => [lensFiltersSection(c)],
      DeckPage.correction => [LensSection(editor: c.editor)],
      DeckPage.longExposure => [?longExposureSection(c)],
      DeckPage.hdr => [?hdrHighlightsSection(c)],
      DeckPage.films => [PhoneFilms(editor: c.editor)],
      DeckPage.format => [?filmFormatSection(c)],
      DeckPage.lab => [?developmentSection(c)],
      DeckPage.grain => [...grainControls(c), newGrainPatternButton(c)],
      DeckPage.grainModel => grainModelControls(c),
      DeckPage.grainAdjust => filmGrainControls(c),
      DeckPage.halation => [?glowSection(c)],
      DeckPage.emulsion => [?colourSeparationSection(c)],
      // The phone has no inspector heading to chart the tone curve above, so Output shows it.
      DeckPage.output => [
          if (c.editor.toneCurveShown) ToneCurveChart(editor: c.editor),
          ...printOutputControls(c, strip: c.hasFilm ? PhoneMedia(controls: c) : null),
          InfoRow('Color space', printColorSpaceLabel(c)),
        ],
      DeckPage.printAdjust => printAdjustControls(c),
      DeckPage.printHdr => [?hdrSection(c)],
      DeckPage.lamp => [?lampSection(c)],
      DeckPage.frame => [PrintFrameSection(editor: c.editor)],
      // The films a negative can be read as are a strip of pictures here, as a photograph's are.
      DeckPage.negative => [
          PhoneFilms(editor: c.editor),
          negativeFilmSection(c, picker: false),
        ],
      DeckPage.filmBase => [
          filmBaseSection(c),
          if (c.editor.negatives.readsCurrent) densityWindowSection(c),
        ],
      DeckPage.pictureArea => pictureAreaPage(c),
      DeckPage.scanColour => c.editor.negatives.readsCurrent
          ? [scanSetupSection(c, lightFrames: false), scanCorrectionSection(c), noiseSection(c)]
          : [scanColourSection(c), noiseSection(c), ?updateReadingSection(c)],
      DeckPage.lightSource => [?lightSourceSection(c)],
      DeckPage.roll => rollPanel(c),
      DeckPage.select => selectivePanel(c),
      DeckPage.crop => cropPage(c),
    };

/// The tools' pages keep their sections' titles: a tool has many, on one page.
bool flatPage(DeckPage page) =>
    page != DeckPage.select && page != DeckPage.pictureArea;
