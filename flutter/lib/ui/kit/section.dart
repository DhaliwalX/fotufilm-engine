// An inspector section: a panel of its own with a bold title that folds it, whose controls stack
// with the editor's control gap. The everyday sections start open and the rest folded; one
// that holds a change says so with a dot beside its title, open or folded, and offers to put it
// back. Under FlatSections, as on a phone's sheet page, a section is its controls alone.
import 'package:flutter/widgets.dart';

import '../theme/theme.dart';
import 'buttons.dart';
import 'help.dart';
import 'icons.dart';
import 'spring.dart';

/// Sections drawn as their controls alone, with no title to fold them under: a phone's sheet
/// page names them in its tab, and a section made of others shows theirs as its own. The
/// sections inside them keep their disclosures.
class FlatSections extends InheritedWidget {
  const FlatSections({
    super.key,
    this.flat = true,
    this.gap = PhoneMetrics.controlGap,
    required super.child,
  });
  final bool flat;

  /// The space between a flat section's controls.
  final double gap;

  static FlatSections? _of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<FlatSections>();

  static bool of(BuildContext context) => _of(context)?.flat ?? false;

  @override
  bool updateShouldNotify(FlatSections oldWidget) => oldWidget.flat != flat || oldWidget.gap != gap;
}

/// Where the sections under it keep whether they are open: each under `scope` and its title, so
/// a section says nothing of its namesake in another panel. Without one, a section is as it
/// starts each time it is built.
class SectionFoldScope extends InheritedWidget {
  const SectionFoldScope({
    super.key,
    required this.scope,
    required this.isOpen,
    required this.onFold,
    required super.child,
  });
  final String scope;

  /// Whether the section `id` is open, given how it starts.
  final bool Function(String id, bool initially) isOpen;

  /// The section `id` opened or folded by hand.
  final void Function(String id, bool open, bool initially) onFold;

  static SectionFoldScope? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<SectionFoldScope>();

  @override
  bool updateShouldNotify(SectionFoldScope oldWidget) => oldWidget.scope != scope;
}

class Section extends StatefulWidget {
  const Section({
    super.key,
    required this.title,
    required this.children,
    this.count = 0,
    this.detail,
    this.initiallyOpen = true,
    this.changed = false,
    this.onReset,
  });
  final String title;
  final List<Widget> children;

  /// How many things it holds, after its title. Not part of the title, which its folding is kept
  /// by: a section stays open as its count changes.
  final int count;

  /// Optional explanation shown behind a `?` help button beside the section title.
  final String? detail;

  /// Folded at first: what is set once in a while, below the everyday sections.
  final bool initiallyOpen;

  /// Whether the section holds a change from how a new edit has it: a dot beside its title, so
  /// a folded section still says there is something in it.
  final bool changed;

  /// Puts the section's controls back, offered beside the title while it is [changed].
  final VoidCallback? onReset;

  @override
  State<Section> createState() => _SectionState();
}

class _SectionState extends State<Section> with PointerTint {
  /// Open or folded by hand since it was built, where nothing keeps it.
  bool? _toggled;

  String _id(SectionFoldScope folds) => '${folds.scope}/${widget.title}';

  Widget _controls(double gap) => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        for (var i = 0; i < widget.children.length; i++) ...[
          if (i > 0) SizedBox(height: gap),
          widget.children[i],
        ],
      ]);

  @override
  Widget build(BuildContext context) {
    final flat = FlatSections._of(context);
    if (flat != null && flat.flat) {
      return FlatSections(flat: false, child: _controls(flat.gap));
    }
    final palette = Palette.of(context);
    final folds = SectionFoldScope.of(context);
    final open = folds != null
        ? folds.isOpen(_id(folds), widget.initiallyOpen)
        : _toggled ?? widget.initiallyOpen;
    void toggle() {
      folds?.onFold(_id(folds), !open, widget.initiallyOpen);
      setState(() => _toggled = !open);
    }

    // A section inside another is a plain disclosure there: one card, not a card in a card.
    final nested = _SectionCard.of(context);
    final header = Row(children: [
      Expanded(
        child: tinted(
          onTap: toggle,
          label: widget.changed ? '${widget.title}, changed' : widget.title,
          expanded: open,
          child: Container(
            height: Metrics.sectionTitleHeight,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            decoration: BoxDecoration(
              color: hovered ? palette.text.withValues(alpha: .05) : null,
              borderRadius: BorderRadius.circular(Metrics.radius),
            ),
            child: Row(children: [
              AppIcon(open ? 'chevronDown' : 'chevronRight', size: 16, color: palette.text),
              const SizedBox(width: 4),
              Flexible(
                child: Text(widget.count > 0 ? '${widget.title} · ${widget.count}' : widget.title,
                    overflow: TextOverflow.ellipsis,
                    style: editorText(context, size: TextSizes.section, weight: FontWeight.w700)),
              ),
              if (widget.changed)
                Container(
                  key: const ValueKey('sectionChanged'),
                  width: Metrics.sectionDot,
                  height: Metrics.sectionDot,
                  margin: const EdgeInsets.only(left: 6),
                  decoration: BoxDecoration(color: palette.accent, shape: BoxShape.circle),
                ),
            ]),
          ),
        ),
      ),
      if (widget.changed && widget.onReset != null)
        InlineButton('Reset',
            tooltip: 'Put ${widget.title} back as it started.', onPressed: widget.onReset),
      if (widget.detail != null) HelpButton(detail: widget.detail, size: 14),
    ]);
    // The body springs open and shut, the sections below moving to make it room.
    final body = SpringSize(
      alignment: Alignment.topCenter,
      child: open
          ? Padding(
              padding: nested ? Metrics.sectionBodyPadding : Metrics.sectionCardBodyPadding,
              child: _controls(Metrics.controlGap),
            )
          : const SizedBox(width: double.infinity),
    );
    final section =
        Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [header, body]);
    if (nested) return Padding(padding: Metrics.sectionPadding, child: section);
    // Each section is a panel of its own, its title and its controls together, apart from the
    // next: where one ends and another begins shows at a glance, open or folded.
    return Padding(
      padding: Metrics.sectionCardGap,
      child: Container(
        key: const ValueKey('sectionCard'),
        padding: Metrics.sectionCardPadding,
        decoration: BoxDecoration(
          color: palette.text.withValues(alpha: .04),
          borderRadius: BorderRadius.circular(Metrics.sectionCardRadius),
          border: Border.all(color: palette.border, width: .7),
        ),
        child: _SectionCard(child: section),
      ),
    );
  }
}

/// Marks what is inside a section's card.
class _SectionCard extends InheritedWidget {
  const _SectionCard({required super.child});

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_SectionCard>() != null;

  @override
  bool updateShouldNotify(_SectionCard oldWidget) => false;
}
