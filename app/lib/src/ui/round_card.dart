import 'package:material_ui/material_ui.dart';

import '../rust/api/crisp.dart' show Census;
import '../vote_flow.dart';
import 'format.dart';
import 'round_status.dart';
import 'theme.dart';
import 'widgets.dart';

/// The current round: its status, when voting is open and whether this voter may vote.
class RoundCard extends StatelessWidget {
  const RoundCard({super.key, required this.round, required this.now});

  final RoundView round;

  /// The chain's clock now, in unix seconds.
  final int now;

  @override
  Widget build(BuildContext context) {
    final phase = roundPhase(round, now);
    final start = round.e3.inputWindowStart;
    final end = round.commitmentDeadline ?? round.e3.inputWindowEnd;
    final (title, detail) = switch (phase) {
      RoundPhase.waitingForKey => ('Waiting for the committee', 'The committee is making the round key. This takes a few minutes.'),
      RoundPhase.notOpen => ('Voting opens soon', 'Opens ${formatLocal(start)}.'),
      RoundPhase.open => ('Voting is open', '${formatDuration(Duration(seconds: end - now))} left. Closes ${formatLocal(end)}.'),
      RoundPhase.closed => ('Voting is closed', 'Voting has closed. The result appears here when the committee publishes it.'),
      RoundPhase.tallied => ('Results are in', 'The round ended and the tally is below.'),
      RoundPhase.failed => ('This round failed', 'The committee could not finish it. No result will come.'),
    };
    final server = round.server;
    return Panel(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
          Expanded(
            child: Semantics(
              label: 'Round ${round.e3Id}',
              excludeSemantics: true,
              child: Wrap(crossAxisAlignment: WrapCrossAlignment.center, spacing: 8, children: [
                const Meta('Round'),
                Text(shorten(round.e3Id.toString(), head: 6, tail: 4), style: AppText.monoMeta.copyWith(color: AppColors.ink)),
              ]),
            ),
          ),
          const SizedBox(width: 8),
          _pill(phase),
        ]),
        const SizedBox(height: 14),
        Semantics(header: true, child: Text(title, style: AppText.headline)),
        const SizedBox(height: 4),
        Text(detail, style: AppText.bodyMuted),
        const SizedBox(height: 12),
        const Rule(),
        const SizedBox(height: 6),
        FactRow('Voting opens', formatLocal(start)),
        FactRow('Voting closes', formatLocal(end)),
        if (server != null) FactRow('Ballots cast', '${server.voteCount}', mono: true),
        _eligibility(phase),
      ]),
    );
  }

  Widget _pill(RoundPhase phase) => switch (phase) {
        RoundPhase.open => const StatusPill('Open', color: AppColors.green, background: AppColors.greenSoft),
        RoundPhase.waitingForKey => const StatusPill('Waiting for key', color: AppColors.warning, background: AppColors.warningSoft),
        RoundPhase.notOpen => const StatusPill('Not open yet', color: AppColors.warning, background: AppColors.warningSoft),
        RoundPhase.closed => const StatusPill('Closed', color: AppColors.muted, background: AppColors.chrome),
        RoundPhase.tallied => const StatusPill('Tallied', color: AppColors.ink, background: AppColors.chrome),
        RoundPhase.failed => const StatusPill('Failed', color: AppColors.negative, background: AppColors.negativeSoft),
      };

  Widget _eligibility(RoundPhase phase) {
    final eligible = round.eligible;
    final power = round.census == Census.onchain && eligible ? ' (voting power ${round.balance})' : '';
    // Whether this voter is in the census only matters while voting can still happen.
    final live = phase == RoundPhase.open || phase == RoundPhase.notOpen || phase == RoundPhase.waitingForKey;
    final color = eligible ? AppColors.green : (live ? AppColors.warning : AppColors.muted);
    return FactRow(
      'You',
      eligible ? 'Eligible$power' : 'Not in the census',
      valueColor: color,
      leading: live || eligible ? Icon(eligible ? Icons.check_circle_outline : Icons.info_outline, size: 16, color: color) : null,
    );
  }
}
