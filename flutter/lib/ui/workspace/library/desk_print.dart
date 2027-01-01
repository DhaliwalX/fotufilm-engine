// One photograph on its white paper outside the desk's own rows: a folder's newest in the sidebar,
// and the picked one over its information.
import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../../../model/desk.dart';
import '../../../model/library_model.dart';
import '../../theme/theme.dart';
import '../picture.dart';
import 'desk_pictures.dart';

class DeskPrint extends StatelessWidget {
  const DeskPrint(this.photo, this.pictures, {super.key, required this.within, required this.border});
  final LibraryPhoto photo;

  /// Where its picture comes from, which was asked for it.
  final DeskPictures pictures;

  /// The most room it takes, and the paper round the picture.
  final Size within;
  final double border;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: pictures,
        builder: (context, _) {
          final image = pictures[photo.key]?.image;
          final shape = printShape(pictures.library.shapes.of(photo.key));
          final height = math.min(within.height - 2 * border, (within.width - 2 * border) / shape);
          return Container(
            width: height * shape + 2 * border,
            height: height + 2 * border,
            padding: EdgeInsets.all(border),
            decoration: BoxDecoration(color: DeskColors.paper, boxShadow: [
              BoxShadow(
                  color: const Color(0x47000000),
                  offset: Offset(0, math.min(3, border * .6)),
                  blurRadius: border * 1.3),
            ]),
            child: image == null
                ? const ColoredBox(color: DeskColors.unprinted)
                : ClipRect(child: EnginePicture(image, fit: BoxFit.cover)),
          );
        },
      );
}
