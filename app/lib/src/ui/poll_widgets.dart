import 'package:material_ui/material_ui.dart';

import '../aztec/poll_models.dart';
import 'format.dart';
import 'theme.dart';
import 'widgets.dart';

/// The status label of a poll.
class PollPill extends StatelessWidget {
  const PollPill(this.phase, {super.key});

  final PollPhase phase;

  @override
  Widget build(BuildContext context) => switch (phase) {
        PollPhase.open => const StatusPill('Open', color: AppColors.green, background: AppColors.greenSoft),
        PollPhase.preparing => const StatusPill('Preparing', color: AppColors.warning, background: AppColors.warningSoft),
        PollPhase.scheduled => const StatusPill('Not open yet', color: AppColors.warning, background: AppColors.warningSoft),
        PollPhase.tallying => const StatusPill('Counting', color: AppColors.muted, background: AppColors.chrome),
        PollPhase.decrypting => const StatusPill('Decrypting', color: AppColors.muted, background: AppColors.chrome),
        PollPhase.finalResult => const StatusPill('Result', color: AppColors.ink, background: AppColors.chrome),
        PollPhase.failed => const StatusPill('Failed', color: AppColors.negative, background: AppColors.negativeSoft),
        PollPhase.stalled => const StatusPill('Stalled', color: AppColors.negative, background: AppColors.negativeSoft),
      };
}

/// One line of what the poll says about its phase.
(String, String) phaseText(Poll poll, PollPhase phase, int now) => switch (phase) {
      PollPhase.preparing => ('Preparing the poll', 'The committee is making the poll key and the keeper is relaying it to Aztec. This takes a few minutes.'),
      PollPhase.scheduled => ('Voting opens soon', 'Opens ${formatLocal(poll.opensAt)}.'),
      PollPhase.open => ('Voting is open', '${formatDuration(Duration(seconds: poll.closesAt - now))} left. Closes ${formatLocal(poll.closesAt)}.'),
      PollPhase.tallying => ('Voting is closed', 'The ballots are being sealed on Aztec and counted.'),
      PollPhase.decrypting => ('Decrypting the result', 'The committee is decrypting the tally.'),
      PollPhase.finalResult => ('Results are in', 'The poll ended and the tally is below.'),
      PollPhase.failed => ('This poll failed', 'The committee could not finish it. No result will come.'),
      PollPhase.stalled => ('This poll stalled', 'The committee never published a key before the window closed. No ballot can be cast.'),
    };

/// What a voter has to prove to take part, in plain words.
class RulesRows extends StatelessWidget {
  const RulesRows(this.rules, {super.key});

  final PollRules rules;

  @override
  Widget build(BuildContext context) => Column(children: [
        FactRow('Age', rules.ageText),
        FactRow('Nationality', rules.nationalityText),
        FactRow('Documents', rules.documentsText),
      ]);
}

/// A poll in the list.
class PollListItem extends StatelessWidget {
  const PollListItem({super.key, required this.poll, required this.now, required this.current, required this.onTap});

  final Poll poll;
  final int now;
  final bool current;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final phase = poll.phase(now, null);
    final org = poll.metadata?.organisation;
    return Semantics(
      button: true,
      label: '${poll.title}. ${phaseText(poll, phase, now).$1}',
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Panel(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
              Expanded(child: Meta(current ? 'Current poll${org == null ? '' : '  ·  $org'}' : (org ?? 'Round ${poll.shortId}'))),
              const SizedBox(width: 8),
              PollPill(phase),
            ]),
            const SizedBox(height: 10),
            Text(poll.title, style: AppText.panel),
            const SizedBox(height: 6),
            Text(phaseText(poll, phase, now).$2, style: AppText.bodyMuted),
            const SizedBox(height: 10),
            if (poll.tally != null) Meta('Result: ${[for (var i = 0; i < poll.tally!.length; i++) '${poll.optionLabel(i)} ${poll.tally![i]}'].join(' · ')}')
            else Meta('${formatLocal(poll.opensAt)} to ${formatLocal(poll.closesAt)}'),
            const SizedBox(height: 2),
            Meta('${poll.rules.ageText} · ${poll.rules.nationalityText} · ${poll.rules.documentsText}'),
          ]),
        ),
      ),
    );
  }
}
