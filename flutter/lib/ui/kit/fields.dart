// Spectrum's fields at size S: a bare text field, the switch, the picker and the info row.
import 'package:material_ui/material_ui.dart'
    show InputBorder, InputDecoration, Material, MaterialType, TextField, TextSelectionTheme,
        TextSelectionThemeData;
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import 'buttons.dart';
import 'focus.dart';
import 'help.dart';
import 'icons.dart';
import 'menu.dart';

/// A text field in the editor's type with no chrome of its own; callers draw the fill.
class EditableField extends StatelessWidget {
  const EditableField({
    super.key,
    required this.controller,
    this.focusNode,
    required this.style,
    this.autofocus = false,
    this.selectsAll,
    this.onSubmitted,
    this.onChanged,
    this.placeholder,
  });

  final TextEditingController controller;
  final FocusNode? focusNode;
  final TextStyle style;
  final bool autofocus;

  /// Whether it selects its text as the keys come to it; by default as the system's fields do.
  final bool? selectsAll;
  final ValueChanged<String>? onSubmitted, onChanged;
  final String? placeholder;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    return Material(
      type: MaterialType.transparency,
      child: TextSelectionTheme(
        data: TextSelectionThemeData(
          cursorColor: palette.accent,
          selectionColor: palette.accent.withValues(alpha: .3),
        ),
        child: TextField(
          controller: controller,
          focusNode: focusNode,
          style: style,
          autofocus: autofocus,
          selectAllOnFocus: selectsAll,
          cursorHeight: style.fontSize! + 2,
          cursorWidth: 1.2,
          onSubmitted: onSubmitted,
          onChanged: onChanged,
          decoration: InputDecoration(
            isDense: true,
            isCollapsed: true,
            border: InputBorder.none,
            hintText: placeholder,
            hintStyle: style.copyWith(color: palette.muted),
          ),
        ),
      ),
    );
  }
}

/// Spectrum's SearchField at size S: a rounded field with the search glyph before what is typed.
class SearchField extends StatelessWidget {
  const SearchField({
    super.key,
    required this.controller,
    this.placeholder = 'Search',
    this.autofocus = false,
    this.onSubmitted,
    required this.onChanged,
  });

  final TextEditingController controller;
  final String placeholder;
  final bool autofocus;
  final ValueChanged<String>? onSubmitted;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    return Container(
      height: Metrics.control,
      decoration: BoxDecoration(
          color: palette.fieldFill, borderRadius: BorderRadius.circular(Metrics.control / 2)),
      padding: const EdgeInsets.symmetric(horizontal: 8),
      child: Row(children: [
        AppIcon('search', size: 15, color: palette.text.withValues(alpha: .8)),
        const SizedBox(width: 6),
        Expanded(
          child: EditableField(
            controller: controller,
            style: editorText(context),
            autofocus: autofocus,
            placeholder: placeholder,
            onSubmitted: onSubmitted,
            onChanged: onChanged,
          ),
        ),
      ]),
    );
  }
}

/// A name above a control, with the catalogue's help beside it.
class FieldLabel extends StatelessWidget {
  const FieldLabel(this.label, {super.key, this.detail});
  final String label;
  final String? detail;

  @override
  Widget build(BuildContext context) {
    // A phone names its controls in caps.
    final phone = PhoneStyle.of(context);
    return Row(children: [
      Flexible(
        child: Text(phone ? label.toUpperCase() : label,
            overflow: TextOverflow.ellipsis,
            style: phone
                ? capsText(context)
                : editorText(context,
                    size: TextSizes.label, color: Palette.of(context).text.withValues(alpha: .75))),
      ),
      HelpButton(detail: detail, size: phone ? 12 : 14),
    ]);
  }
}

/// Spectrum's Switch at size S, with its label and help.
class SwitchRow extends StatelessWidget {
  const SwitchRow({
    super.key,
    required this.label,
    required this.value,
    required this.onChanged,
    this.detail,
    this.readout,
    this.enabled = true,
  });

  final String label;
  final bool value;
  final ValueChanged<bool> onChanged;
  final String? detail;
  final String? readout;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    return Opacity(
      opacity: enabled ? 1 : .45,
      child: Row(children: [
        KeyTarget(
          onActivate: enabled ? () => onChanged(!value) : null,
          label: label,
          toggled: value,
          child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: enabled ? () => onChanged(!value) : null,
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Container(
              width: 23,
              height: 13,
              padding: const EdgeInsets.all(2.5),
              decoration: BoxDecoration(
                color: value ? palette.gray800 : palette.switchOff,
                borderRadius: BorderRadius.circular(7),
              ),
              alignment: value ? Alignment.centerRight : Alignment.centerLeft,
              child: Container(
                width: 8,
                height: 8,
                decoration: BoxDecoration(color: palette.gray25, shape: BoxShape.circle),
              ),
            ),
            const SizedBox(width: 8),
            Text(label, style: editorText(context, size: TextSizes.label)),
          ]),
        ),
        ),
        HelpButton(detail: detail),
        if (readout != null) ...[
          const Spacer(),
          Text(
            readout!,
            style: editorText(
              context,
              size: TextSizes.caption,
              color: value ? palette.gray700 : palette.muted,
            ),
          ),
        ],
      ]),
    );
  }
}

class PickerOption<T> {
  const PickerOption(this.value, this.label, {this.enabled = true, this.icon, this.detail});
  final T value;
  final String label;

  /// Shown after the label in the menu, to tell options of one name apart.
  final String? detail;

  /// Drawn before the label, in the field and in the menu: an icon's app name or a glyph's name.
  final String? icon;

  /// Listed but greyed out (Spectrum's `disabledKeys`).
  final bool enabled;
}

/// Spectrum's Picker at size S: its label above, a filled field with the choice and a chevron,
/// and a menu of the choices under it.
class PickerField<T> extends StatelessWidget {
  const PickerField({
    super.key,
    this.label,
    this.detail,
    required this.value,
    required this.options,
    required this.onChanged,
    this.enabled = true,
    this.placeholder,
    this.search,
  });

  final String? label, detail;

  /// Shown when `value` is none of the options.
  final String? placeholder;

  /// Shown in a search field over the options, for a list too long to read through; null has none.
  final String? search;
  final T value;
  final List<PickerOption<T>> options;
  final ValueChanged<T> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final current = options.where((o) => o.value == value).firstOrNull;
    return Opacity(
      opacity: enabled ? 1 : .45,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (label != null) ...[
          FieldLabel(label!, detail: detail),
          const SizedBox(height: 3),
        ],
        Builder(builder: (anchor) {
          final open = enabled
              ? () => showMenu(anchor, matchWidth: true, search: search, [
                    for (final o in options)
                      MenuItem(
                        label: o.label,
                        icon: o.icon,
                        detail: o.detail,
                        checked: o.value == value,
                        onSelected: o.enabled ? () => onChanged(o.value) : null,
                      ),
                  ])
              : null;
          return KeyTarget(
            onActivate: open,
            label: label,
            value: current?.label ?? placeholder,
            child: PressTrigger(
            onPress: open,
            child: Container(
              height: Metrics.control,
              padding: const EdgeInsets.only(left: 8, right: 6),
              decoration: BoxDecoration(
                  color: palette.gray100, borderRadius: BorderRadius.circular(Metrics.radius)),
              child: Row(children: [
                if (current?.icon != null) ...[
                  AppIcon(current!.icon!, size: 18),
                  const SizedBox(width: 6),
                ],
                Expanded(
                  child: Text(current?.label ?? placeholder ?? '',
                      overflow: TextOverflow.ellipsis, style: editorText(context)),
                ),
                AppIcon('chevronDown', size: 16),
              ]),
            ),
          ),
          );
        }),
      ]),
    );
  }
}

/// A label on the left and a muted value on the right (`.info-row`).
class InfoRow extends StatelessWidget {
  const InfoRow(this.label, this.value, {super.key});
  final String label, value;

  @override
  Widget build(BuildContext context) => Row(
        mainAxisAlignment: MainAxisAlignment.spaceBetween,
        children: [
          Text(label, style: editorText(context, size: TextSizes.label)),
          Flexible(
            child: Text(value,
                textAlign: TextAlign.right,
                overflow: TextOverflow.ellipsis,
                style: editorText(context, size: TextSizes.label, color: Palette.of(context).muted)),
          ),
        ],
      );
}

/// A muted note under controls (`.medium-detail`).
class Note extends StatelessWidget {
  const Note(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Text(text,
      style: editorText(context, size: TextSizes.label, color: Palette.of(context).muted, height: 1.45));
}
