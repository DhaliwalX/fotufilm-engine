// The app: the editor's palette for the system's appearance, around the workspace, drawn larger
// on a phone, where it takes the phone's editor and its dark palette.
import 'package:material_ui/material_ui.dart' show MaterialApp, ThemeData;
import 'package:flutter/widgets.dart';

import '../model/editor.dart';
import '../ui/theme/theme.dart';
import 'environment.dart';
import 'host_window.dart';
import 'touch_scale.dart';
import 'window_buttons.dart';
import 'workspace.dart';

class FotufilmApp extends StatelessWidget {
  const FotufilmApp({super.key, required this.editor});
  final EditorModel editor;

  @override
  Widget build(BuildContext context) {
    // The editor follows the system's appearance; FOTUFILM_APPEARANCE=light|dark overrides it
    // (an environment variable on the desktop, a query parameter in a browser).
    final forced = environment('FOTUFILM_APPEARANCE');
    final dark = forced == null || forced.isEmpty
        ? MediaQuery.platformBrightnessOf(context) == Brightness.dark
        : forced == 'dark';
    // A phone takes the phone's editor, always dark (FOTUFILM_PHONE=1 forces it).
    final phone = phoneScreen(MediaQuery.sizeOf(context),
        mobile: mobilePlatform, forced: environment('FOTUFILM_PHONE') == '1');
    final palette = phone ? phonePalette : (dark ? Palette.darkPalette : Palette.light);
    return MaterialApp(
      title: 'Fotufilm',
      debugShowCheckedModeBanner: false,
      theme: ThemeData(fontFamily: editorFont, useMaterial3: true),
      // A phone draws everything larger, the menus and dialogs too (touch_scale.dart).
      builder: (context, child) => ValueListenableBuilder(
        valueListenable: HostWindow.reducesMotion,
        builder: (context, still, child) {
          final media = MediaQuery.of(context);
          return MediaQuery(
              data: media.copyWith(disableAnimations: media.disableAnimations || still),
              child: child!);
        },
        child: WindowButtons(palette: palette, child: TouchScale(child: child!)),
      ),
      home: PaletteScope(
        palette: palette,
        child: Workspace(editor: editor, phone: phone),
      ),
    );
  }
}
