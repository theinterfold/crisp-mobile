import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'format.dart';
import 'theme.dart';
import 'widgets.dart';

/// Where a step of a multi-step action stands.
enum RowState { done, active, pending }

class StepRow extends StatelessWidget {
  const StepRow({super.key, required this.label, required this.state, this.number, this.detail, this.since, this.took, this.failed = false});

  final String label;
  final RowState state;

  /// The 1-based position of the step, shown in its circle while it waits.
  final int? number;
  final String? detail;

  /// When the work named by [detail] began: the detail then shows how long it has been running.
  final DateTime? since;
  final Duration? took;
  final bool failed;

  @override
  Widget build(BuildContext context) {
    final active = state == RowState.active;
    final Widget marker = switch (state) {
      RowState.done => const _Marker(fill: AppColors.green, border: AppColors.green, child: Icon(Icons.check, size: 14, color: AppColors.paper)),
      RowState.active when failed => const _Marker(border: AppColors.negative, child: Icon(Icons.close, size: 14, color: AppColors.negative)),
      RowState.active => const Spinner(size: 24),
      RowState.pending => _Marker(border: AppColors.stroke, child: Text('${number ?? ''}', style: AppText.monoMeta.copyWith(fontSize: 11, height: 1))),
    };
    final status = switch (state) { RowState.done => 'done', RowState.active => 'in progress', RowState.pending => 'waiting' };
    return Semantics(
      label: '$label, $status',
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 7),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SizedBox(width: 28, height: 24, child: Align(alignment: Alignment.centerLeft, child: marker)),
          const SizedBox(width: 10),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(
                label,
                style: AppText.body.copyWith(
                  fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                  color: state == RowState.pending ? AppColors.muted : AppColors.ink,
                ),
              ),
              if (detail != null) since == null ? Text(detail!, style: AppText.meta) : ElapsedText(detail!, since: since!, style: AppText.meta),
            ]),
          ),
          if (took != null) Padding(padding: const EdgeInsets.only(left: 8, top: 2), child: Text(formatSeconds(took!), style: AppText.monoMeta)),
        ]),
      ),
    );
  }
}

/// The 24 pt circle of a step: filled when done, outlined otherwise.
class _Marker extends StatelessWidget {
  const _Marker({required this.border, required this.child, this.fill});

  final Color border;
  final Color? fill;
  final Widget child;

  @override
  Widget build(BuildContext context) => Container(
        width: 24,
        height: 24,
        alignment: Alignment.center,
        decoration: BoxDecoration(color: fill ?? AppColors.paper, shape: BoxShape.circle, border: Border.all(color: border)),
        child: child,
      );
}

/// `text · 12 s`, the seconds counting up from [since].
class ElapsedText extends StatefulWidget {
  const ElapsedText(this.text, {super.key, required this.since, this.style});

  final String text;
  final DateTime since;
  final TextStyle? style;

  @override
  State<ElapsedText> createState() => _ElapsedTextState();
}

class _ElapsedTextState extends State<ElapsedText> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => mounted ? setState(() {}) : null);
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final seconds = DateTime.now().difference(widget.since).inSeconds;
    return Text('${widget.text} · $seconds s', style: widget.style);
  }
}
