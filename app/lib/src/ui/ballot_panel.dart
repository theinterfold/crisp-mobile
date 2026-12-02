import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../submissions.dart';
import '../vote_flow.dart';
import 'format.dart';
import 'round_status.dart';
import 'theme.dart';
import 'widgets.dart';

/// What the phone is doing while it makes this session's ballot.
class ProvingProgress {
  const ProvingProgress({required this.active, required this.detail, required this.startedAt, required this.clock});

  /// Index into [proveSteps] of the step in progress.
  final int active;

  /// What the active step is doing right now (the label of the vote flow).
  final String detail;

  /// When each step began, on [clock]. `null` for a step that has not begun.
  final List<Duration?> startedAt;
  final Stopwatch clock;
}

/// The ballot of the current round: the proof steps while it is made, then where it stands on
/// Sepolia. A ballot from an earlier session has no steps to show, only its status.
class BallotPanel extends StatefulWidget {
  const BallotPanel({
    super.key,
    required this.casting,
    required this.progress,
    required this.submission,
    required this.tracking,
    required this.trackingError,
    required this.txUrl,
    required this.optionLabel,
  });

  final bool casting;

  /// Present for a ballot made in this session, so the steps and their times can be shown.
  final ProvingProgress? progress;
  final Submission? submission;
  final BallotTracking? tracking;
  final String? trackingError;
  final String Function(String hash) txUrl;
  final String optionLabel;

  @override
  State<BallotPanel> createState() => _BallotPanelState();
}

class _BallotPanelState extends State<BallotPanel> {
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted && widget.casting) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final tracking = widget.tracking;
    final confirmed = tracking?.txStatus == 'success';
    final reverted = tracking?.txStatus == 'reverted';
    final progress = widget.progress;
    final casting = widget.casting;

    final String title;
    final String body;
    final Widget badge;
    if (casting) {
      title = 'Proving on your phone';
      body = 'Your phone makes three zero-knowledge proofs. It takes about 30 seconds. '
          'Your choice stays secret: it leaves this phone only encrypted. Keep the app open.';
      badge = const Icon(Icons.lock_outline, size: 24);
    } else if (reverted) {
      title = 'Sepolia rejected the ballot';
      body = 'The transaction reverted, so the ballot is not in the round. Cast your vote again.';
      badge = const Icon(Icons.error_outline, color: AppColors.negative, size: 24);
    } else if (confirmed) {
      title = 'Vote confirmed';
      body = 'Your encrypted ballot is on Sepolia. Nobody can see your choice.';
      badge = const Icon(Icons.check_circle, color: AppColors.green, size: 24);
    } else {
      title = 'Vote sent';
      body = 'The relay is sending your ballot to Sepolia. This usually takes under a minute.';
      badge = const Icon(Icons.schedule, size: 24);
    }

    final clock = progress?.clock;
    return Panel(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
          badge,
          const SizedBox(width: 12),
          Expanded(child: Semantics(header: true, liveRegion: true, child: Text(title, style: AppText.panel))),
          if (clock != null && casting) Text(formatClock(clock.elapsed), style: AppText.mono.copyWith(color: AppColors.muted)),
        ]),
        const SizedBox(height: 8),
        Text(body, style: AppText.bodyMuted),
        if (progress != null) ...[
          const SizedBox(height: 16),
          _steps(progress, confirmed: confirmed, failed: reverted),
        ],
        if (!casting && widget.submission != null) ...[
          const SizedBox(height: 12),
          const Rule(),
          const SizedBox(height: 6),
          ..._details(widget.submission!, tracking),
        ],
      ]),
    );
  }

  Widget _steps(ProvingProgress p, {required bool confirmed, required bool failed}) {
    // Once the relay has the ballot the vote flow is over: the next step waits for the chain.
    final active = widget.casting ? p.active : (confirmed ? proveSteps.length : confirmStep);
    return Column(children: [
      for (var i = 0; i < proveSteps.length; i++)
        _StepRow(
          label: proveSteps[i],
          state: i < active ? _StepState.done : (i == active ? _StepState.active : _StepState.pending),
          detail: i == active && widget.casting ? p.detail : null,
          took: i < active && i < proveSteps.length - 1 ? _took(p, i) : null,
          failed: failed && i == confirmStep,
        ),
    ]);
  }

  Duration? _took(ProvingProgress p, int i) {
    final begin = p.startedAt[i];
    final end = p.startedAt[i + 1] ?? (i == proveSteps.length - 2 ? p.clock.elapsed : null);
    return begin == null || end == null ? null : end - begin;
  }

  List<Widget> _details(Submission submission, BallotTracking? tracking) {
    final hash = submission.txHash;
    final selection = tracking?.selection;
    return [
      FactRow('Your choice', widget.optionLabel),
      if (selection != null) FactRow('In the tally', _selection(selection.status, selection.reason)),
      FactRow('Transaction', hash == null ? 'Waiting for the relay' : shortAddress(hash), mono: hash != null),
      if (hash != null) ...[
        const SizedBox(height: 8),
        Row(children: [
          Expanded(child: AppButton(label: 'View on Sepolia', icon: Icons.open_in_new, kind: ButtonKind.outline, onPressed: () => openLink(context, widget.txUrl(hash)))),
          const SizedBox(width: 8),
          OutlinedButton(
            onPressed: () => copyText(context, widget.txUrl(hash), 'Copied the transaction link'),
            style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48), padding: EdgeInsets.zero),
            child: const Icon(Icons.content_copy_outlined, size: 18, semanticLabel: 'Copy transaction link'),
          ),
        ]),
      ],
      if (tracking?.availability?.message != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(tracking!.availability!.message!, style: AppText.bodyMuted)),
      if (widget.trackingError != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text('Could not refresh the status. Pull down to try again.', style: AppText.meta.copyWith(color: AppColors.negative))),
    ];
  }

  String _selection(String status, String? reason) => switch (status) {
        'selected' => 'Selected',
        'selection_pending' => 'Waiting',
        'excluded' => 'Not counted${reason == null ? '' : ' ($reason)'}',
        _ => 'Not indexed yet',
      };
}

enum _StepState { done, active, pending }

class _StepRow extends StatelessWidget {
  const _StepRow({required this.label, required this.state, this.detail, this.took, this.failed = false});

  final String label;
  final _StepState state;
  final String? detail;
  final Duration? took;
  final bool failed;

  @override
  Widget build(BuildContext context) {
    final active = state == _StepState.active;
    final Widget marker = switch (state) {
      _StepState.done => const Icon(Icons.check_circle, size: 20, color: AppColors.green),
      _StepState.active when failed => const Icon(Icons.cancel, size: 20, color: AppColors.negative),
      _StepState.active => const _ActiveDot(),
      _StepState.pending => const Icon(Icons.circle_outlined, size: 20, color: AppColors.stroke),
    };
    final status = switch (state) { _StepState.done => 'done', _StepState.active => 'in progress', _StepState.pending => 'waiting' };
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
                  color: state == _StepState.pending ? AppColors.muted : AppColors.ink,
                ),
              ),
              if (detail != null) Text(detail!, style: AppText.meta),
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
