import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'format.dart';
import 'theme.dart';
import 'widgets.dart';

/// Where a step of a multi-step action stands.
enum RowState { done, active, pending }

class StepRow extends StatelessWidget {
  const StepRow({super.key, required this.label, required this.state, this.detail, this.since, this.took, this.failed = false});

  final String label;
  final RowState state;
  final String? detail;

  /// When the work named by [detail] began: the detail then shows how long it has been running.
  final DateTime? since;
  final Duration? took;
  final bool failed;

  @override
  Widget build(BuildContext context) {
    final active = state == RowState.active;
    final Widget marker = switch (state) {
      RowState.done => const Icon(Icons.check_circle, size: 20, color: AppColors.green),
      RowState.active when failed => const Icon(Icons.cancel, size: 20, color: AppColors.negative),
      RowState.active => const _ActiveDot(),
      RowState.pending => const Icon(Icons.circle_outlined, size: 20, color: AppColors.stroke),
    };
    final status = switch (state) { RowState.done => 'done', RowState.active => 'in progress', RowState.pending => 'waiting' };
    return Semantics(
      label: '$label, $status',
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 7),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SizedBox(width: 24, height: 24, child: Center(child: marker)),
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

/// The marker of the step in progress.
class _ActiveDot extends StatelessWidget {
  const _ActiveDot();

  @override
  Widget build(BuildContext context) => const Spinner(size: 20);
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
