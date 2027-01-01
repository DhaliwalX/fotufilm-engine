// What's New: each release's features, an icon beside what it is and what it does, in two columns
// where the window is wide enough. A phone has it as a page over the whole screen.
import 'package:flutter/widgets.dart';

import '../../model/whats_new.dart';
import '../kit/kit.dart';
import '../theme/theme.dart';
import 'app_dialogs.dart';

class WhatsNewDialog extends StatelessWidget {
  const WhatsNewDialog({super.key, required this.onClose, this.page = false});
  final VoidCallback onClose;

  /// Fills a phone's screen instead of a card.
  final bool page;

  static const _title = 'What’s New';
  static const _wide = 800.0;

  @override
  Widget build(BuildContext context) {
    if (page) return _Page(onClose: onClose);
    final columns = MediaQuery.sizeOf(context).width >= _wide + 32 ? 2 : 1;
    return AppDialogCard(
      title: _title,
      width: columns == 2 ? _wide : 460,
      onDismiss: onClose,
      actions: [PillButton('Done', variant: ButtonVariant.accent, onPressed: onClose)],
      children: _releases(context, columns),
    );
  }
}

class _Page extends StatelessWidget {
  const _Page({required this.onClose});
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) => PhoneStyle(
        child: Builder(builder: (context) {
          final insets = MediaQuery.paddingOf(context);
          return ColoredBox(
            color: Palette.of(context).page,
            child: DefaultTextStyle(
              style: editorText(context),
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                    24 + insets.left, insets.top, 24 + insets.right, 16 + insets.bottom),
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Expanded(
                    child: ListView(padding: const EdgeInsets.only(top: 32), children: [
                      Semantics(
                        header: true,
                        child: Text(WhatsNewDialog._title,
                            style: editorText(context, size: 28, weight: FontWeight.w700)),
                      ),
                      const SizedBox(height: 8),
                      ..._releases(context, 1),
                    ]),
                  ),
                  const SizedBox(height: 12),
                  PillButton('Continue',
                      expand: true, variant: ButtonVariant.accent, onPressed: onClose),
                ]),
              ),
            ),
          );
        }),
      );
}

List<Widget> _releases(BuildContext context, int columns) => [
      for (final (i, release) in whatsNewHere.indexed) ...[
        if (i > 0) const SizedBox(height: 12),
        Text('Fotufilm ${release.version}',
            style: editorText(context, weight: FontWeight.w500, color: Palette.of(context).muted)),
        const SizedBox(height: 18),
        for (var at = 0; at < release.items.length; at += columns)
          Padding(
            padding: const EdgeInsets.only(bottom: 20),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(child: _Feature(release.items[at])),
              if (columns == 2) ...[
                const SizedBox(width: 36),
                Expanded(
                  child: at + 1 < release.items.length
                      ? _Feature(release.items[at + 1])
                      : const SizedBox(),
                ),
              ],
            ]),
          ),
      ],
    ];

class _Feature extends StatelessWidget {
  const _Feature(this.item);
  final WhatsNewItem item;

  @override
  Widget build(BuildContext context) => Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        AppIcon(item.icon, size: 24),
        const SizedBox(width: 14),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(item.title,
                style: editorText(context, size: TextSizes.heading, weight: FontWeight.w700)),
            const SizedBox(height: 2),
            Text(item.detail,
                style: editorText(context, height: 1.45, color: Palette.of(context).muted)),
          ]),
        ),
      ]);
}
