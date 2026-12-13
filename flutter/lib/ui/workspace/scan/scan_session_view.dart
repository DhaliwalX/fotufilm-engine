// The scan session over the library: the folder the rolls go into and the camera across the top,
// the camera's live view, and beside it the sharpness meter, the magnifier and the focus steps.
// The arrow keys step the focus while it is shown, and Space captures the frame, which is saved
// into the folder and shown as a positive.
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../../model/editor.dart';
import '../../../model/scan_session.dart';
import '../../kit/kit.dart';
import '../../theme/theme.dart';
import '../dialogs.dart';
import '../editing_dialogs.dart' show NameField;
import '../library/library_folders.dart' show Spinner;

class ScanSessionView extends StatefulWidget {
  const ScanSessionView({super.key, required this.editor});
  final EditorModel editor;

  @override
  State<ScanSessionView> createState() => _ScanSessionViewState();
}

class _ScanSessionViewState extends State<ScanSessionView> {
  ScanSession get scan => widget.editor.scan;
  final _keys = FocusNode(debugLabel: 'scan session');
  bool _wasOpen = false;

  @override
  void initState() {
    super.initState();
    scan.addListener(_changed);
  }

  @override
  void dispose() {
    scan.removeListener(_changed);
    _keys.dispose();
    super.dispose();
  }

  void _changed() {
    setState(() {});
    // Shown, the session takes the keyboard.
    if (scan.open && !_wasOpen) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && scan.open) _keys.requestFocus();
      });
    }
    _wasOpen = scan.open;
  }

  /// Left and Right step the focus nearer and farther, five steps with Shift; minus and plus
  /// change the magnification; Space captures. With a captured frame showing, Left and Right
  /// go through the captured frames and Escape goes back to the live view.
  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final keys = HardwareKeyboard.instance;
    if (keys.isMetaPressed || keys.isControlPressed || keys.isAltPressed) {
      return KeyEventResult.ignored;
    }
    final times = keys.isShiftPressed ? 5 : 1;
    if (event.logicalKey == LogicalKeyboardKey.space) {
      // One press, one frame: a key held down does not fill the folder.
      if (event is KeyDownEvent) scan.capture();
      return KeyEventResult.handled;
    }
    if (scan.viewing != null) {
      switch (event.logicalKey) {
        case LogicalKeyboardKey.arrowLeft:
          scan.browse(-1);
        case LogicalKeyboardKey.arrowRight:
          scan.browse(1);
        case LogicalKeyboardKey.escape:
          scan.view(null);
        default:
          return KeyEventResult.ignored;
      }
      return KeyEventResult.handled;
    }
    switch (event.logicalKey) {
      case LogicalKeyboardKey.arrowLeft:
        scan.nudge(-1, times: times);
      case LogicalKeyboardKey.arrowRight:
        scan.nudge(1, times: times);
      case LogicalKeyboardKey.minus:
        scan.magnify(scan.magnification - 1);
      case LogicalKeyboardKey.equal || LogicalKeyboardKey.add:
        scan.magnify(scan.magnification + 1);
      default:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    if (!scan.open) return const SizedBox.shrink();
    final palette = Palette.of(context);
    return Focus(
      focusNode: _keys,
      onKeyEvent: _key,
      child: Listener(
        // A click anywhere in the session gives the arrow keys back to the focus.
        onPointerDown: (_) => _keys.requestFocus(),
        child: ColoredBox(
          color: palette.page,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _Header(scan: scan),
              Container(height: 1, color: palette.border),
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Expanded(child: _LiveView(scan: scan)),
                    Container(width: 1, color: palette.border),
                    SizedBox(width: 272, child: _FocusPanel(scan: scan)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The folder the rolls are scanned into, the camera, and Done.
class _Header extends StatelessWidget {
  const _Header({required this.scan});
  final ScanSession scan;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final live = scan.camera == ScanCamera.live;
    final camera = switch (scan.camera) {
      // A camera over the network says so: its live view is the slower of the two.
      ScanCamera.live => '${scan.cameraName ?? 'Camera'}${scan.overNetwork ? ' · Network' : ''}',
      ScanCamera.connecting => 'Connecting…',
      ScanCamera.failed => 'Camera not ready',
      ScanCamera.searching => 'No camera',
    };
    return Container(
      constraints: const BoxConstraints(minHeight: 48),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      child: Row(
        children: [
          Text(
            'Scan',
            style: editorText(context, size: TextSizes.section, weight: FontWeight.w700),
          ),
          const SizedBox(width: 16),
          // The folder takes the room left, so the camera and Done stay at the right.
          Expanded(
            child: Row(
              children: [
                AppIcon('folder', size: 16, color: palette.muted),
                const SizedBox(width: 6),
                Flexible(
                  child: HoverTip(
                    message: scan.folder,
                    child: Text(
                      _shortPath(scan.folder ?? ''),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: editorText(context, color: palette.muted),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                InlineButton(
                  'Change…',
                  tooltip: 'Scan into another folder',
                  onPressed: scan.chooseFolder,
                ),
              ],
            ),
          ),
          const SizedBox(width: 16),
          Container(
            width: 8,
            height: 8,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: live ? const Color(0xFF2DA55B) : palette.muted.withValues(alpha: .5),
            ),
          ),
          const SizedBox(width: 6),
          Text(camera, style: editorText(context, color: live ? palette.text : palette.muted)),
          const SizedBox(width: 16),
          PillButton('Done', variant: ButtonVariant.accent, onPressed: scan.close),
        ],
      ),
    );
  }

  /// The folder with its parent, which is how a roll's place is told apart: "Scans/2026".
  static String _shortPath(String path) {
    final parts = path.split('/').where((part) => part.isNotEmpty).toList();
    return parts.length <= 2 ? path : '…/${parts.sublist(parts.length - 2).join('/')}';
  }
}

/// The camera's live view, or what stands in for it: how to connect one, the cameras to choose
/// from, or why one is not showing.
class _LiveView extends StatelessWidget {
  const _LiveView({required this.scan});
  final ScanSession scan;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    return ColoredBox(
      color: palette.canvas,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: scan.viewing != null
            ? _Captured(scan: scan, capture: scan.viewing!)
            : _camera(context),
      ),
    );
  }

  Widget _camera(BuildContext context) => switch (scan.camera) {
    ScanCamera.live => ValueListenableBuilder(
      valueListenable: scan.frame,
      builder: (context, frame, _) => frame == null
          ? const _Notice(title: 'Starting the live view…')
          : _Picture(scan: scan, frame: frame),
    ),
    ScanCamera.connecting => _Notice(title: 'Connecting to ${scan.cameraName ?? 'the camera'}…'),
    ScanCamera.failed => _Notice(
      title: scan.problem ?? 'The camera could not be connected.',
      action: PillButton('Try Again', onPressed: scan.retry),
    ),
    ScanCamera.searching =>
      scan.cameras.length > 1
          ? _Notice(
              title: 'Choose a camera',
              action: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final camera in scan.cameras)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: PillButton(camera.name, onPressed: () => scan.connect(camera.id)),
                    ),
                ],
              ),
            )
          : _Notice(
              title: 'Connect a camera',
              detail:
                  scan.problem ??
                  'Plug the camera in with a USB cable and switch it on, or join it to '
                      'this computer\'s Wi-Fi network. Its live view shows here as soon '
                      'as it is found.',
              action: InlineButton(
                key: cameraAddressButtonKey,
                scan.cameraAddress == null
                    ? 'Camera Address…'
                    : 'Camera Address: ${scan.cameraAddress}',
                tooltip: 'Say where a camera on the network is, if it is not found by itself',
                onPressed: () =>
                    showModal(context, (close) => _AddressDialog(scan: scan, onClose: close)),
              ),
            ),
  };
}

/// A captured frame in place of the live view: its positive, its name and place among the
/// frames captured, and the way back.
class _Captured extends StatelessWidget {
  const _Captured({required this.scan, required this.capture});
  final ScanSession scan;
  final ScanCapture capture;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final at = scan.captures.indexOf(capture);
    final positive = capture.positive;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            PillButton('Live View', key: liveViewButtonKey, onPressed: () => scan.view(null)),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                '${capture.name} · ${at + 1} of ${scan.captures.length}',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: editorText(context, color: palette.muted),
              ),
            ),
            QuietButton(
              icon: 'chevronLeft',
              tooltip: 'The frame before (←)',
              onPressed: at > 0 ? () => scan.browse(-1) : null,
            ),
            // The frame after: the same arrow, turned.
            Transform.flip(
              flipX: true,
              child: QuietButton(
                icon: 'chevronLeft',
                tooltip: 'The frame after (→)',
                onPressed: at < scan.captures.length - 1 ? () => scan.browse(1) : null,
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        Expanded(
          child: positive != null
              ? RawImage(image: positive, fit: BoxFit.contain, filterQuality: FilterQuality.medium)
              : capture.developing
              ? const _Notice(title: 'Developing the positive…')
              : _Notice(
                  title: 'No positive for this frame',
                  detail:
                      '${capture.problem ?? 'It could not be developed.'} '
                      'The file is saved in the folder.',
                ),
        ),
      ],
    );
  }
}

/// Live View, for tests to press.
final liveViewButtonKey = GlobalKey(debugLabel: 'live view');

/// Capture and the newest captured frame, for tests to press.
final captureButtonKey = GlobalKey(debugLabel: 'capture');
final capturedFrameKey = GlobalKey(debugLabel: 'captured frame');

/// Capture, and under it the newest frame captured: its positive small, which a click shows
/// large in place of the live view.
class _CapturePanel extends StatelessWidget {
  const _CapturePanel({required this.scan});
  final ScanSession scan;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final muted = editorText(context, color: palette.muted, height: 1.4);
    final live = scan.camera == ScanCamera.live;
    final newest = scan.captures.isEmpty ? null : scan.captures.last;
    final count = scan.captures.length;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        HoverTip(
          message: 'Take the picture and save it into the folder (Space)',
          child: PillButton(
            scan.capturing ? 'Capturing…' : 'Capture',
            key: captureButtonKey,
            variant: ButtonVariant.accent,
            expand: true,
            onPressed: live && scan.canCapture && !scan.capturing ? scan.capture : null,
          ),
        ),
        if (live && !scan.canCapture) ...[
          const SizedBox(height: 6),
          Text('This camera does not take pictures from a computer.', style: muted),
        ],
        if (newest != null) ...[
          const SizedBox(height: 10),
          HoverTip(
            message: identical(scan.viewing, newest) ? 'Back to the live view' : 'Show it large',
            child: MouseRegion(
              cursor: SystemMouseCursors.click,
              child: GestureDetector(
                key: capturedFrameKey,
                behavior: HitTestBehavior.opaque,
                onTap: () => scan.view(identical(scan.viewing, newest) ? null : newest),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(Metrics.radius),
                  child: AspectRatio(
                    aspectRatio: newest.positive == null
                        ? 3 / 2
                        : newest.positive!.width / newest.positive!.height,
                    child: ColoredBox(
                      color: palette.canvas,
                      child: newest.positive != null
                          ? RawImage(
                              image: newest.positive,
                              fit: BoxFit.cover,
                              filterQuality: FilterQuality.medium,
                            )
                          : Center(
                              child: newest.developing
                                  ? Spinner(color: palette.muted, size: 16)
                                  : AppIcon('negative', size: 20, color: palette.muted),
                            ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Text(
            newest.name,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: editorText(context),
          ),
          Text(
            newest.developing
                ? 'Developing the positive…'
                : newest.positive == null
                ? 'Saved. ${newest.problem ?? 'Its positive could not be developed.'}'
                : count == 1
                ? '1 frame captured'
                : '$count frames captured',
            style: muted,
          ),
        ],
      ],
    );
  }
}

/// Camera Address…, for tests to press.
final cameraAddressButtonKey = GlobalKey(debugLabel: 'camera address');

/// Camera Address…: where a camera on the network is, for one that does not announce itself.
class _AddressDialog extends StatefulWidget {
  const _AddressDialog({required this.scan, required this.onClose});
  final ScanSession scan;
  final VoidCallback onClose;

  @override
  State<_AddressDialog> createState() => _AddressDialogState();
}

class _AddressDialogState extends State<_AddressDialog> {
  late final _address = TextEditingController(text: widget.scan.cameraAddress ?? '');
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _focus.requestFocus());
  }

  @override
  void dispose() {
    _address.dispose();
    _focus.dispose();
    super.dispose();
  }

  void _confirm() {
    widget.scan.setCameraAddress(_address.text);
    widget.onClose();
  }

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    return CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): widget.onClose},
      child: DialogCard(
        title: 'Camera Address',
        width: 400,
        actions: [
          const Spacer(),
          PillButton('Cancel', onPressed: widget.onClose),
          PillButton('Done', variant: ButtonVariant.accent, onPressed: _confirm),
        ],
        children: [
          Text(
            'A camera on this network is found by itself. If yours is not, enter the IP address '
            'its network menu shows, such as 192.168.1.20. Leave this empty to forget it.',
            style: editorText(context, color: palette.muted, height: 1.4),
          ),
          const SizedBox(height: 12),
          NameField(controller: _address, focusNode: _focus, onSubmitted: (_) => _confirm()),
        ],
      ),
    );
  }
}

class _Notice extends StatelessWidget {
  const _Notice({required this.title, this.detail, this.action});
  final String title;
  final String? detail;
  final Widget? action;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    return Center(
      // A long reason in a short window scrolls.
      child: SingleChildScrollView(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                title,
                textAlign: TextAlign.center,
                style: editorText(context, size: TextSizes.heading, weight: FontWeight.w500),
              ),
              if (detail != null) ...[
                const SizedBox(height: 8),
                Text(
                  detail!,
                  textAlign: TextAlign.center,
                  style: editorText(context, color: palette.muted, height: 1.4),
                ),
              ],
              if (action != null) ...[const SizedBox(height: 16), action!],
            ],
          ),
        ),
      ),
    );
  }
}

/// The live-view picture, fitted. With the whole picture showing and a camera that takes a
/// focus point, a click chooses where the magnifier looks, marked by a frame.
class _Picture extends StatelessWidget {
  const _Picture({required this.scan, required this.frame});
  final ScanSession scan;
  final ScanFrame frame;

  @override
  Widget build(BuildContext context) {
    final image = frame.image;
    final places = scan.movesFocusPoint && scan.magnification == 0;
    return Center(
      child: AspectRatio(
        aspectRatio: image.width / image.height,
        child: LayoutBuilder(
          builder: (context, box) {
            final size = box.biggest;
            return MouseRegion(
              cursor: places ? SystemMouseCursors.precise : MouseCursor.defer,
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapUp: places
                    ? (tap) => scan.focusOn(
                        tap.localPosition.dx / size.width,
                        tap.localPosition.dy / size.height,
                      )
                    : null,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    RawImage(image: image, fit: BoxFit.fill, filterQuality: FilterQuality.medium),
                    if (places)
                      Positioned(
                        left: scan.point.x * size.width - _mark / 2,
                        top: scan.point.y * size.height - _mark / 2,
                        width: _mark,
                        height: _mark,
                        // A white frame with a dark edge, which shows on a thin negative and
                        // a dense one, and leaves the picture inside it as it is.
                        child: IgnorePointer(
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              border: Border.all(color: const Color(0x99000000), width: 2.5),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.all(.5),
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  border: Border.all(color: const Color(0xFFFFFFFF), width: 1.5),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  static const _mark = 44.0;
}

/// Beside the live view: Capture and the newest frame, how sharp the live view is, the focus
/// steps, and the magnifier.
class _FocusPanel extends StatelessWidget {
  const _FocusPanel({required this.scan});
  final ScanSession scan;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final live = scan.camera == ScanCamera.live;
    final muted = editorText(context, color: palette.muted, height: 1.4);
    Widget title(String text) => Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(text, style: editorText(context, weight: FontWeight.w700)),
    );
    final position = scan.position == 0
        ? 'At the mark'
        : '${scan.position.abs()} ${scan.position.abs() == 1 ? 'step' : 'steps'} '
              '${scan.position < 0 ? 'nearer' : 'farther'}';
    return ColoredBox(
      color: palette.panel,
      child: SingleChildScrollView(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _CapturePanel(scan: scan),
              const SizedBox(height: 20),
              title('Sharpness'),
              ValueListenableBuilder(
                valueListenable: scan.frame,
                builder: (context, frame, _) =>
                    _SharpnessMeter(frame: live ? frame : null, onClear: scan.clearBest),
              ),
              const SizedBox(height: 20),
              title('Focus'),
              SegmentedControl<FocusStep>(
                items: [for (final step in FocusStep.values) (step, step.label)],
                selected: scan.step,
                onChanged: scan.setStep,
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  Expanded(
                    child: HoverTip(
                      message: 'Focus nearer (←)',
                      child: PillButton(
                        '‹ Near',
                        expand: true,
                        onPressed: live && scan.limit >= 0 ? () => scan.nudge(-1) : null,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: HoverTip(
                      message: 'Focus farther (→)',
                      child: PillButton(
                        'Far ›',
                        expand: true,
                        onPressed: live && scan.limit <= 0 ? () => scan.nudge(1) : null,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(child: Text(position, style: editorText(context))),
                  InlineButton(
                    'Mark here',
                    tooltip: 'Count the steps from where the lens is now',
                    onPressed: live && scan.position != 0 ? scan.markPosition : null,
                  ),
                ],
              ),
              if (scan.limit != 0) ...[
                const SizedBox(height: 6),
                Text('The lens is at its ${scan.limit < 0 ? 'near' : 'far'} end.', style: muted),
              ],
              if (live && scan.problem != null) ...[
                const SizedBox(height: 10),
                _Problem(message: scan.problem!, onDismiss: scan.dismissProblem),
              ],
              const SizedBox(height: 10),
              Text(
                'One step is the smallest the lens moves: ${FocusStep.medium.label} is '
                '${FocusStep.medium.steps} of them and ${FocusStep.coarse.label} '
                '${FocusStep.coarse.steps}. ← and → step the focus, five steps with Shift.',
                style: muted,
              ),
              if (scan.magnifications > 0) ...[
                const SizedBox(height: 20),
                title('Magnify'),
                Row(
                  children: [
                    QuietButton(
                      icon: 'minus',
                      tooltip: 'Magnify less (−)',
                      onPressed: live && scan.magnification > 0
                          ? () => scan.magnify(scan.magnification - 1)
                          : null,
                    ),
                    Expanded(
                      child: Text(
                        scan.magnification == 0
                            ? 'Whole picture'
                            : 'Step ${scan.magnification} of ${scan.magnifications}',
                        textAlign: TextAlign.center,
                        style: editorText(context),
                      ),
                    ),
                    QuietButton(
                      icon: 'plus',
                      tooltip: 'Magnify more (+)',
                      onPressed: live && scan.magnification < scan.magnifications
                          ? () => scan.magnify(scan.magnification + 1)
                          : null,
                    ),
                    QuietButton(
                      icon: 'fit',
                      tooltip: 'Whole picture',
                      onPressed: live && scan.magnification > 0 ? () => scan.magnify(0) : null,
                    ),
                  ],
                ),
                const SizedBox(height: 6),
                Text(
                  scan.movesFocusPoint
                      ? 'The camera magnifies its own live view, so the grain shows at full '
                            'detail. With the whole picture showing, click it to choose where.'
                      : 'The camera magnifies its own live view, so the grain shows at full detail.',
                  style: muted,
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// How sharp the live view is against the sharpest it has been: the bar fills as the focus
/// nears its best and turns green there.
class _SharpnessMeter extends StatelessWidget {
  const _SharpnessMeter({required this.frame, required this.onClear});
  final ScanFrame? frame;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    final sharpness = frame?.sharpness, best = frame?.best;
    final part = sharpness == null || best == null || best <= 0
        ? 0.0
        : (sharpness / best).clamp(0.0, 1.0);
    final atBest = part >= .97;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(4),
          child: SizedBox(
            height: 8,
            child: Stack(
              fit: StackFit.expand,
              children: [
                ColoredBox(color: palette.gray100),
                FractionallySizedBox(
                  alignment: Alignment.centerLeft,
                  widthFactor: part,
                  child: ColoredBox(color: atBest ? const Color(0xFF2DA55B) : palette.accent),
                ),
              ],
            ),
          ),
        ),
        const SizedBox(height: 6),
        Row(
          children: [
            Expanded(
              child: Text(
                sharpness == null
                    ? 'No reading'
                    : atBest
                    ? 'Sharpest so far'
                    : '${(part * 100).round()}% of the sharpest',
                style: editorText(context),
              ),
            ),
            InlineButton(
              'Reset',
              tooltip: 'Measure against the sharpest from now on',
              onPressed: sharpness == null ? null : onClear,
            ),
          ],
        ),
      ],
    );
  }
}

/// What a focus drive or the magnifier could not do, until it is dismissed.
class _Problem extends StatelessWidget {
  const _Problem({required this.message, required this.onDismiss});
  final String message;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final palette = Palette.of(context);
    return Container(
      padding: const EdgeInsets.fromLTRB(10, 8, 4, 8),
      decoration: BoxDecoration(
        color: palette.gray100,
        borderRadius: BorderRadius.circular(Metrics.radius),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(child: Text(message, style: editorText(context, height: 1.4))),
          QuietButton(icon: 'close', tooltip: 'Dismiss', iconSize: 14, onPressed: onDismiss),
        ],
      ),
    );
  }
}
