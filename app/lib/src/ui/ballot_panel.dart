import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../submissions.dart';
import '../vote_flow.dart';
import 'format.dart';
import 'round_status.dart';
import 'steps.dart';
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
        StepRow(
          label: proveSteps[i],
          state: i < active ? RowState.done : (i == active ? RowState.active : RowState.pending),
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
    final finalizeTx = submission.txHash;
    final publishTx = tracking?.publishTx ?? submission.publishTxHash;
    // While the relay waits for the data-availability receipt the only hash is the publishInput one.
    final recorded = finalizeTx != null && finalizeTx != publishTx;
    final selection = tracking?.selection;
    return [
      FactRow('Your choice', widget.optionLabel),
      if (selection != null) FactRow('In the tally', _selection(selection.status, selection.reason)),
      FactRow('Ballot verified on Sepolia', publishTx == null ? 'Waiting for the relay' : shortAddress(publishTx), mono: publishTx != null),
      if (publishTx != null) _txButtons(publishTx, 'publishInput'),
      if (recorded) ...[
        FactRow('Availability recorded', shortAddress(finalizeTx), mono: true),
        _txButtons(finalizeTx, 'finalizeInput'),
      ],
      if (tracking?.availability?.message != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(tracking!.availability!.message!, style: AppText.bodyMuted)),
      if (widget.trackingError != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text('Could not refresh the status. Pull down to try again.', style: AppText.meta.copyWith(color: AppColors.negative))),
    ];
  }

  /// The Sepolia link of a transaction and a button that copies it. `name` is the contract call, for the labels.
  Widget _txButtons(String hash, String name) => Padding(
        padding: const EdgeInsets.only(top: 4, bottom: 8),
        child: Row(children: [
          Expanded(child: AppButton(label: 'View $name on Sepolia', icon: Icons.open_in_new, kind: ButtonKind.outline, onPressed: () => openLink(context, widget.txUrl(hash)))),
          const SizedBox(width: 8),
          OutlinedButton(
            onPressed: () => copyText(context, widget.txUrl(hash), 'Copied the transaction link'),
            style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48), padding: EdgeInsets.zero),
            child: const Icon(Icons.content_copy_outlined, size: 18, semanticLabel: 'Copy transaction link'),
          ),
        ]),
      );

  String _selection(String status, String? reason) => switch (status) {
        'selected' => 'Selected',
        'selection_pending' => 'Waiting',
        'excluded' => 'Not counted${reason == null ? '' : ' ($reason)'}',
        _ => 'Not indexed yet',
      };
}
