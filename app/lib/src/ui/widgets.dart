import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';

import '../aztec/aztec_config.dart';
import 'errors.dart';
import 'theme.dart';

/// A white surface with a 1 px stroke: the web's `.card`, the one container of the app.
class Panel extends StatelessWidget {
  const Panel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(20),
    this.color = AppColors.paper,
    this.border = AppColors.stroke,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final Color color;
  final Color border;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: color,
      borderRadius: AppRadius.border,
      border: Border.all(color: border),
    ),
    child: Padding(
      padding: padding,
      child: SizedBox(width: double.infinity, child: child),
    ),
  );
}

/// The top bar of every page, as on the web: "CRISP Poll" in Gramercy on the mint chrome, with a hairline under it. It reaches up behind the
/// status bar. A page that is not the home shows a back button in [leading].
class BrandBar extends StatelessWidget {
  const BrandBar({super.key, this.leading});

  final Widget? leading;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: const BoxDecoration(
      color: AppColors.mint,
      border: Border(bottom: BorderSide(color: AppColors.mintLine)),
    ),
    child: SafeArea(
      bottom: false,
      child: SizedBox(
        height: 56,
        // A fixed-height bar: its text scales a little, so it never outgrows the bar.
        child: MediaQuery.withClampedTextScaling(
          maxScaleFactor: 1.15,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: [
                Semantics(
                  header: true,
                  child: const Text('CRISP Poll', style: TextStyle(fontFamily: 'Gramercy', fontSize: 24, height: 1, letterSpacing: -0.72, color: AppColors.ink)),
                ),
                const Spacer(),
                ?leading,
              ],
            ),
          ),
        ),
      ),
    ),
  );
}

/// Where the long copy lives: the web app, which this app links to instead of repeating.
abstract final class SiteLinks {
  static const howItWorks = '$kSiteUrl/about';
  static const faq = '$kSiteUrl/faq';

  /// Interfold's pilot-inquiry page.
  static const contact = 'https://www.theinterfold.com/participate';
}

/// The persistent notice under the [BrandBar] of every page of a testnet build; a mainnet build shows none.
class TestnetNotice extends StatelessWidget {
  const TestnetNotice({super.key});

  @override
  Widget build(BuildContext context) => kIsMainnet ? const SizedBox.shrink() : Semantics(
    container: true,
    child: Container(
      width: double.infinity,
      color: AppColors.ink,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: MediaQuery.withClampedTextScaling(
        maxScaleFactor: 1.2,
        child: Text.rich(
          const TextSpan(
            children: [
              TextSpan(text: 'Testnet demo', style: TextStyle(fontWeight: FontWeight.w600)),
              TextSpan(text: ' · For testing only. Not for sensitive polling.'),
            ],
          ),
          style: AppText.meta.copyWith(fontSize: 12, color: AppColors.paper),
        ),
      ),
    ),
  );
}

/// An underlined text link that opens [url] in the browser. 44 pt target.
class TextLink extends StatelessWidget {
  const TextLink(this.label, {super.key, required this.url});

  final String label;
  final String url;

  @override
  Widget build(BuildContext context) => Semantics(
    link: true,
    child: Material(
      type: MaterialType.transparency,
      child: InkWell(
        onTap: () => openLink(context, url),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Align(
            alignment: Alignment.centerLeft,
            widthFactor: 1,
            child: Text(label, style: AppText.bodyMuted.copyWith(decoration: TextDecoration.underline, color: AppColors.ink)),
          ),
        ),
      ),
    ),
  );
}

/// A scrolling page under the [BrandBar] that keeps its content to a readable width on tablets and big phones, and supports pull to
/// refresh when [onRefresh] is given.
class PageFrame extends StatelessWidget {
  const PageFrame({super.key, required this.children, this.onRefresh, this.barLeading});

  final List<Widget> children;
  final Future<void> Function()? onRefresh;
  final Widget? barLeading;

  @override
  Widget build(BuildContext context) {
    final list = LayoutBuilder(
      builder: (context, constraints) {
        const maxWidth = 560.0;
        final side = constraints.maxWidth > maxWidth + 32 ? (constraints.maxWidth - maxWidth) / 2 : 16.0;
        return ListView(
          physics: const AlwaysScrollableScrollPhysics(),
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          padding: EdgeInsets.fromLTRB(side, 20, side, 24 + MediaQuery.paddingOf(context).bottom),
          children: children,
        );
      },
    );
    // The mint of the header settles into the pale ground, as on the web.
    return Stack(
      children: [
        const Positioned(
          left: 0,
          right: 0,
          top: 0,
          height: 560,
          child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(begin: Alignment.topCenter, end: Alignment.bottomCenter, colors: [AppColors.mint, AppColors.mintPale]),
            ),
          ),
        ),
        Column(
          children: [
            BrandBar(leading: barLeading),
            const TestnetNotice(),
            Expanded(
              child: onRefresh == null
                  ? list
                  : RefreshIndicator(color: AppColors.ink, backgroundColor: AppColors.paper, onRefresh: onRefresh!, child: list),
            ),
          ],
        ),
      ],
    );
  }
}

/// The head of a page, as the web's hero: a mono caps eyebrow, the big Gramercy title and one line under it, centred.
class PageTitle extends StatelessWidget {
  const PageTitle(this.title, {super.key, this.subtitle, this.eyebrow});

  final String title;
  final String? subtitle;
  final String? eyebrow;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(0, 12, 0, 24),
    child: SizedBox(
      width: double.infinity,
      child: Column(
        children: [
          if (eyebrow case final text?)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Text(text.toUpperCase(), style: AppText.eyebrow),
            ),
          // The big title scales less than body text, so a long word never breaks.
          MediaQuery.withClampedTextScaling(
            maxScaleFactor: 1.3,
            child: Semantics(header: true, child: Text(title, style: AppText.title, textAlign: TextAlign.center)),
          ),
          if (subtitle case final text?)
            Padding(
              padding: const EdgeInsets.only(top: 12),
              child: Text(text, style: AppText.bodyMuted.copyWith(fontSize: 15), textAlign: TextAlign.center),
            ),
        ],
      ),
    ),
  );
}

enum ButtonKind { ink, green, outline, ghost }

/// A button, at least 48 pt high (44 when [compact]). Black for generic actions, green for casting a vote, white with a stroke for secondary
/// ones, bare text for the least important.
class AppButton extends StatelessWidget {
  const AppButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.kind = ButtonKind.ink,
    this.icon,
    this.expand = true,
    this.compact = false,
  });

  final String label;
  final VoidCallback? onPressed;
  final ButtonKind kind;
  final IconData? icon;
  final bool expand;

  /// Smaller (44 pt) for an action under a message.
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final child = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (icon != null) ...[Icon(icon, size: 18), const SizedBox(width: 8)],
        Flexible(child: Text(label, textAlign: TextAlign.center)),
      ],
    );
    final size = Size(44, compact ? 44 : 48);
    final text = compact ? AppText.button.copyWith(fontSize: 14) : AppText.button;
    final button = switch (kind) {
      ButtonKind.outline => OutlinedButton(
        onPressed: onPressed,
        style: OutlinedButton.styleFrom(minimumSize: size, textStyle: text),
        child: child,
      ),
      ButtonKind.ghost => TextButton(
        onPressed: onPressed,
        style: TextButton.styleFrom(
          minimumSize: size,
          foregroundColor: AppColors.muted,
          textStyle: text.copyWith(fontWeight: FontWeight.w500),
        ),
        child: child,
      ),
      ButtonKind.green => FilledButton(
        onPressed: onPressed,
        style: FilledButton.styleFrom(backgroundColor: AppColors.green, minimumSize: Size(44, compact ? 44 : 52), textStyle: text),
        child: child,
      ),
      ButtonKind.ink => FilledButton(
        onPressed: onPressed,
        style: FilledButton.styleFrom(minimumSize: size, textStyle: text),
        child: child,
      ),
    };
    return expand ? SizedBox(width: double.infinity, child: button) : button;
  }
}

/// Copy [text] and say so.
Future<void> copyText(BuildContext context, String text, String message) async {
  await Clipboard.setData(ClipboardData(text: text));
  HapticFeedback.selectionClick();
  if (context.mounted) _toast(context, message);
}

/// Open [url] in the browser.
Future<void> openLink(BuildContext context, String url) async {
  final opened = await launchUrl(Uri.parse(url), mode: LaunchMode.externalApplication).catchError((_) => false);
  if (!opened && context.mounted) _toast(context, 'Could not open the link');
}

void _toast(BuildContext context, String message) {
  final messenger = ScaffoldMessenger.of(context);
  messenger
    ..hideCurrentSnackBar()
    ..showSnackBar(SnackBar(content: Text(message), duration: const Duration(seconds: 2)));
}

/// An icon button that copies [text]. 44 pt target.
class CopyButton extends StatelessWidget {
  const CopyButton({super.key, required this.text, required this.what});

  final String text;

  /// What is copied, for the label and the confirmation: `address`.
  final String what;

  @override
  Widget build(BuildContext context) => IconButton(
    tooltip: 'Copy $what',
    onPressed: () => copyText(context, text, 'Copied the $what'),
    icon: const Icon(Icons.content_copy_outlined, size: 18),
  );
}

/// Small text for a label above a value.
class Meta extends StatelessWidget {
  const Meta(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) => Text(text, style: AppText.meta);
}

/// The title of a card, with an optional mono caps note on the right (the web's `.card-title`).
class CardTitle extends StatelessWidget {
  const CardTitle(this.title, {super.key, this.note, this.trailing});

  final String title;
  final String? note;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: 12),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(
          child: Semantics(header: true, child: Text(title, style: AppText.cardTitle)),
        ),
        if (note != null)
          Padding(
            padding: const EdgeInsets.only(left: 8),
            child: Text(note!.toUpperCase(), style: AppText.eyebrow.copyWith(fontSize: 11)),
          ),
        if (trailing != null) Padding(padding: const EdgeInsets.only(left: 8), child: trailing),
      ],
    ),
  );
}

/// A label with its value, on one line while there is room.
class FactRow extends StatelessWidget {
  const FactRow(this.label, this.value, {super.key, this.mono = false, this.valueColor, this.leading, this.stacked = false});

  final String label;
  final String value;
  final bool mono;
  final Color? valueColor;
  final Widget? leading;

  /// Put the value under the label, for a value too long for half a line.
  final bool stacked;

  @override
  Widget build(BuildContext context) {
    final style = (mono ? AppText.mono : AppText.body).copyWith(color: valueColor);
    return Semantics(
      label: '$label: $value',
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: stacked
            ? SizedBox(
                width: double.infinity,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(label, style: AppText.bodyMuted),
                    Text(value, style: style),
                  ],
                ),
              )
            : Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(flex: 4, child: Text(label, style: AppText.bodyMuted)),
                  const SizedBox(width: 12),
                  Expanded(
                    flex: 6,
                    child: Row(
                      mainAxisAlignment: MainAxisAlignment.end,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (leading != null) Padding(padding: const EdgeInsets.only(right: 6, top: 2), child: leading),
                        Flexible(
                          child: Text(value, style: style, textAlign: TextAlign.end),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
      ),
    );
  }
}

/// A thin rule between rows of a [Panel].
class Rule extends StatelessWidget {
  const Rule({super.key});

  @override
  Widget build(BuildContext context) => const Divider(height: 1);
}

/// A status badge, as on the web: mono caps in a small rounded rectangle with a dot, a soft fill and a matching border.
class StatusPill extends StatelessWidget {
  const StatusPill(this.label, {super.key, required this.color, required this.background, required this.border, this.dot = true});

  final String label;
  final Color color;
  final Color background;
  final Color border;
  final bool dot;

  @override
  Widget build(BuildContext context) => Semantics(
    label: 'Status: $label',
    excludeSemantics: true,
    child: DecoratedBox(
      decoration: BoxDecoration(
        color: background,
        borderRadius: AppRadius.border,
        border: Border.all(color: border),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (dot) ...[
              Container(
                width: 6,
                height: 6,
                decoration: BoxDecoration(color: color, shape: BoxShape.circle),
              ),
              const SizedBox(width: 6),
            ],
            Flexible(
              child: Text(label.toUpperCase(), style: AppText.badge.copyWith(color: color)),
            ),
          ],
        ),
      ),
    ),
  );
}

/// A pill with a stroke for a rule of the poll: `Age 18+`. The web's `.chip`.
class RuleChip extends StatelessWidget {
  const RuleChip(this.label, {super.key});

  final String label;

  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: AppColors.paper,
      borderRadius: BorderRadius.circular(999),
      border: Border.all(color: AppColors.stroke),
    ),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      child: Text(label, style: AppText.meta.copyWith(fontWeight: FontWeight.w500)),
    ),
  );
}

/// A message about something that stopped: a rule (warning, on the warm fill) or a failure (negative, on the red fill), with an optional
/// Retry. Copy details stays at hand, as a quiet text button.
class Notice extends StatelessWidget {
  const Notice({super.key, required this.error, this.onRetry, this.extra});

  final UiError error;
  final VoidCallback? onRetry;

  /// More actions under the message.
  final Widget? extra;

  @override
  Widget build(BuildContext context) {
    final warning = error.tone == ErrorTone.warning;
    final color = warning ? AppColors.warningInk : AppColors.negative;
    final copy = !warning && (error.report ?? error.detail) != null;
    return Semantics(
      container: true,
      liveRegion: true,
      child: Panel(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        color: warning ? AppColors.warningSoft : AppColors.negativeSoft,
        border: warning ? AppColors.warningBorder : AppColors.negativeBorder,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.only(top: 2),
                  child: Icon(warning ? Icons.info_outline : Icons.error_outline, size: 20, color: color),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(error.title, style: AppText.section.copyWith(color: color)),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(error.message, style: AppText.body.copyWith(color: color)),
            if (!warning && error.detail != null && error.detail != error.message) ...[
              const SizedBox(height: 8),
              Text(error.detail!, style: AppText.monoMeta.copyWith(fontSize: 11), maxLines: 4, overflow: TextOverflow.ellipsis),
            ],
            if (copy || onRetry != null || extra != null) const SizedBox(height: 8),
            if (extra != null) ...[extra!, const SizedBox(height: 8)],
            if (onRetry != null) AppButton(label: 'Retry', icon: Icons.refresh, kind: ButtonKind.outline, compact: true, onPressed: onRetry),
            if (copy)
              AppButton(
                label: 'Copy details',
                icon: Icons.content_copy_outlined,
                kind: ButtonKind.ghost,
                compact: true,
                onPressed: () => copyText(context, error.report ?? '${error.title}\n${error.message}\n${error.detail}', 'Copied the details'),
              ),
          ],
        ),
      ),
    );
  }
}

/// One choice of a [Segmented] control.
class Segment<T> {
  const Segment(this.value, this.label);
  final T value;
  final String label;
}

/// A segmented control: a chrome track, the selected segment a white surface with a dark outline.
class Segmented<T> extends StatelessWidget {
  const Segmented({super.key, required this.label, required this.value, required this.segments, required this.onChanged, this.enabled = true});

  final String label;
  final T value;
  final List<Segment<T>> segments;
  final ValueChanged<T> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) => Semantics(
    container: true,
    label: label,
    child: DecoratedBox(
      decoration: BoxDecoration(color: AppColors.chrome, borderRadius: AppRadius.border),
      child: Padding(
        padding: const EdgeInsets.all(3),
        child: IntrinsicHeight(
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final s in segments)
                Expanded(
                  child: _SegmentButton(label: s.label, selected: s.value == value, enabled: enabled, onTap: () => onChanged(s.value)),
                ),
            ],
          ),
        ),
      ),
    ),
  );
}

class _SegmentButton extends StatelessWidget {
  const _SegmentButton({required this.label, required this.selected, required this.enabled, required this.onTap});

  final String label;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
    button: true,
    selected: selected,
    enabled: enabled,
    label: label,
    excludeSemantics: true,
    onTap: enabled ? onTap : null,
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: enabled ? onTap : null,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 150),
        constraints: const BoxConstraints(minHeight: 40),
        alignment: Alignment.center,
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
        decoration: BoxDecoration(
          color: selected ? AppColors.paper : Colors.transparent,
          borderRadius: BorderRadius.circular(AppRadius.r - 1),
          border: Border.all(color: selected ? AppColors.ink : Colors.transparent),
        ),
        child: Text(
          label,
          textAlign: TextAlign.center,
          style: AppText.body.copyWith(
            fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
            color: !enabled ? AppColors.muted2 : (selected ? AppColors.ink : AppColors.muted),
          ),
        ),
      ),
    ),
  );
}

/// A pulsing grey bar that stands in for a value that is loading.
class Skeleton extends StatefulWidget {
  const Skeleton({super.key, this.width, this.height = 14});

  final double? width;
  final double height;

  @override
  State<Skeleton> createState() => _SkeletonState();
}

class _SkeletonState extends State<Skeleton> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(vsync: this, duration: const Duration(milliseconds: 1100));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _controller.stop();
    } else if (!_controller.isAnimating) {
      _controller.repeat(reverse: true);
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FadeTransition(
    opacity: Tween<double>(begin: 0.45, end: 1).animate(_controller),
    child: Container(
      width: widget.width,
      height: widget.height,
      decoration: BoxDecoration(color: AppColors.chrome, borderRadius: BorderRadius.circular(3)),
    ),
  );
}

/// A turning arc for work in progress. A still arc when the phone asks for reduced motion.
class Spinner extends StatefulWidget {
  const Spinner({super.key, this.size = 18});

  final double size;

  @override
  State<Spinner> createState() => _SpinnerState();
}

class _SpinnerState extends State<Spinner> with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(vsync: this, duration: const Duration(milliseconds: 900));

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _controller.stop();
    } else if (!_controller.isAnimating) {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SizedBox(
    width: widget.size,
    height: widget.size,
    child: RotationTransition(
      turns: _controller,
      child: const CircularProgressIndicator(value: 0.7, strokeWidth: 2.5, backgroundColor: AppColors.stroke),
    ),
  );
}

/// A disclosure, the web's `.fold`: a hairline, a muted label and a chevron. Closed until opened; [open] opens it from outside (a running
/// action), and the voter can still close it.
class Fold extends StatefulWidget {
  const Fold({super.key, required this.label, required this.child, this.open = false});

  final String label;
  final Widget child;
  final bool open;

  @override
  State<Fold> createState() => _FoldState();
}

class _FoldState extends State<Fold> {
  late bool _open = widget.open;

  @override
  void didUpdateWidget(Fold old) {
    super.didUpdateWidget(old);
    if (widget.open && !old.open) _open = true;
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      const Rule(),
      Semantics(
        button: true,
        expanded: _open,
        label: widget.label,
        excludeSemantics: true,
        onTap: () => setState(() => _open = !_open),
        child: Material(
          type: MaterialType.transparency,
          child: InkWell(
            onTap: () => setState(() => _open = !_open),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Row(
                children: [
                  Expanded(child: Text(widget.label, style: AppText.meta.copyWith(color: _open ? AppColors.ink : AppColors.muted))),
                  Icon(_open ? Icons.keyboard_arrow_up : Icons.keyboard_arrow_down, size: 20, color: AppColors.muted),
                ],
              ),
            ),
          ),
        ),
      ),
      if (_open) Padding(padding: const EdgeInsets.only(bottom: 4), child: widget.child),
    ],
  );
}
