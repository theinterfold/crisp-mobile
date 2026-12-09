import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'aztec/aztec_polls.dart';
import 'aztec/diagnostic_action.dart';
import 'ui/steps.dart';
import 'ui/errors.dart';
import 'ui/theme.dart';
import 'ui/widgets.dart';

/// The diagnostic transaction of the debug entry (`--dart-define=DIAG_ACTION=true`, see [DiagnosticSession]): a button, the steps, "Copy timings".
/// A saved run is resumed when the panel appears; `AUTO_DIAG=true` starts a new one once the engine is up.
class DiagnosticPanel extends StatefulWidget {
  const DiagnosticPanel({super.key, required this.polls});

  final AztecPolls polls;

  @override
  State<DiagnosticPanel> createState() => _DiagnosticPanelState();
}

class _DiagnosticPanelState extends State<DiagnosticPanel> {
  DiagnosticSession? _session;

  @override
  void initState() {
    super.initState();
    unawaited(_resumeOrStart());
  }

  Future<void> _resumeOrStart() async {
    final saved = await DiagnosticSession.hasSaved(widget.polls);
    // A session the voter started while the saved one was being read is not replaced.
    if (!mounted || _session != null) return;
    if (saved || const bool.fromEnvironment('AUTO_DIAG')) _start();
  }

  void _start() {
    _session?.dispose();
    final session = DiagnosticSession(widget.polls)..addListener(() => mounted ? setState(() {}) : null);
    setState(() => _session = session);
    unawaited(session.run());
  }

  @override
  void dispose() {
    _session?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = _session;
    return Panel(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const CardTitle('Diagnostic transaction'),
        const Text('Debug build: an empty Aztec transaction through the same background and resume machinery as a vote.', style: AppText.bodyMuted),
        const SizedBox(height: 12),
        if (s != null) ...[
          if (s.resuming) const Padding(padding: EdgeInsets.only(bottom: 8), child: Text('Resuming from the saved progress…')),
          if (s.error != null) Notice(error: UiError('The diagnostic stopped', s.error!)) else Text(s.detail),
          const SizedBox(height: 8),
          for (final (i, step) in DiagnosticStep.values.indexed)
            StepRow(
              number: i + 1,
              label: diagnosticStepLabel(step),
              state: s.step == DiagnosticStep.done || step.index < s.step.index ? RowState.done : (step == s.step ? RowState.active : RowState.pending),
              failed: s.error != null && step == s.step,
            ),
          const SizedBox(height: 8),
          AppButton(label: 'Copy timings', kind: ButtonKind.ghost, compact: true, onPressed: () => copyText(context, '${s.stopwatch.elapsed.inSeconds} s\n${s.stepsText}\n${s.perfText}', 'Copied the timings')),
          const SizedBox(height: 8),
        ],
        AppButton(label: 'Send a test transaction', kind: ButtonKind.outline, onPressed: s != null && s.active ? null : _start),
      ]),
    );
  }
}
