import 'package:material_ui/material_ui.dart';

import '../aztec/poll_models.dart';
import 'format.dart';
import 'theme.dart';
import 'widgets.dart';

/// The status badge of a poll, in the colours of the web's `.badge`.
class PollPill extends StatelessWidget {
  const PollPill(this.phase, {super.key});

  final PollPhase phase;

  @override
  Widget build(BuildContext context) => switch (phase) {
        PollPhase.open => const StatusPill('Open', color: AppColors.green, background: AppColors.greenSoft, border: AppColors.greenBorder),
        PollPhase.preparing => const StatusPill('Preparing', color: AppColors.info, background: AppColors.infoSoft, border: AppColors.infoBorder),
        PollPhase.scheduled => const StatusPill('Not open yet', color: AppColors.info, background: AppColors.infoSoft, border: AppColors.infoBorder),
        PollPhase.tallying => const StatusPill('Counting', color: AppColors.warning, background: AppColors.warningSoft, border: AppColors.warningBorder),
        PollPhase.decrypting => const StatusPill('Decrypting', color: AppColors.warning, background: AppColors.warningSoft, border: AppColors.warningBorder),
        PollPhase.finalResult => const StatusPill('Result', color: AppColors.paper, background: AppColors.ink, border: AppColors.ink, dot: false),
        PollPhase.failed => const StatusPill('Failed', color: AppColors.negative, background: AppColors.negativeSoft, border: AppColors.negativeBorder),
        PollPhase.stalled => const StatusPill('Stalled', color: AppColors.negative, background: AppColors.negativeSoft, border: AppColors.negativeBorder),
        PollPhase.noBallots => const StatusPill('No ballots', color: AppColors.muted, background: AppColors.surfaceMuted, border: AppColors.stroke),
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
      PollPhase.noBallots => ('No ballots were cast', 'No ballots were cast in this poll, so there is nothing to tally or decrypt.'),
    };

/// The mono caps line above a poll's title: `#1 · INTERFOLD`.
String pollEyebrow(Poll poll) {
  final id = poll.boardId != null ? '#${poll.boardId}' : 'Round ${poll.shortId}';
  final org = poll.metadata?.organisation;
  return (org == null || org.isEmpty ? id : '$id · $org').toUpperCase();
}

/// What a voter has to prove to take part, as the chips of the web: `Age 18+`, `Mock IDs accepted`.
class RuleChips extends StatelessWidget {
  const RuleChips(this.rules, {super.key});

  final PollRules rules;

  @override
  Widget build(BuildContext context) => Wrap(spacing: 6, runSpacing: 6, children: [
        if (rules.minAge > 0) RuleChip('Age ${rules.minAge}+'),
        if (rules.nationalityMode != NationalityMode.none) RuleChip(rules.nationalityText),
        RuleChip(rules.allowMockDocuments ? 'Mock IDs accepted' : 'Real documents only'),
      ]);
}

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

/// A label and a figure on one line, the web's `.stat-line`.
class StatLine extends StatelessWidget {
  const StatLine(this.label, this.value, {super.key});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(child: Text(label, style: AppText.meta)),
          const SizedBox(width: 12),
          Text(value, style: AppText.meta.copyWith(color: AppColors.ink, fontWeight: FontWeight.w600)),
        ]),
      );
}

/// A poll in the list, as the web's `.poll-row`: badge and number, serif title, description, rule chips, and the window under a rule.
class PollListItem extends StatelessWidget {
  const PollListItem({super.key, required this.poll, required this.now, required this.onTap});

  final Poll poll;
  final int now;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final phase = poll.phase(now, null);
    final description = poll.metadata?.description ?? '';
    final tally = poll.tally;
    return Semantics(
      button: true,
      label: '${poll.title}. ${phaseText(poll, phase, now).$1}',
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Panel(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Wrap(spacing: 10, runSpacing: 6, crossAxisAlignment: WrapCrossAlignment.center, children: [
              PollPill(phase),
              Text(pollEyebrow(poll), style: AppText.eyebrow.copyWith(fontSize: 11)),
            ]),
            const SizedBox(height: 12),
            Text(poll.title, style: AppText.card),
            if (description.isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(description, style: AppText.bodyMuted, maxLines: 2, overflow: TextOverflow.ellipsis),
            ],
            const SizedBox(height: 12),
            RuleChips(poll.rules),
            const SizedBox(height: 14),
            const Rule(),
            const SizedBox(height: 10),
            switch (phase) {
              PollPhase.open => StatLine('Closes in', formatDuration(Duration(seconds: poll.closesAt - now))),
              PollPhase.scheduled || PollPhase.preparing => StatLine('Opens', formatLocal(poll.opensAt)),
              _ => StatLine('Closed', formatLocal(poll.closesAt)),
            },
            if (tally != null)
              StatLine('Result', [for (var i = 0; i < tally.length; i++) '${poll.optionLabel(i)} ${tally[i]}'].join(' · '))
            else
              StatLine('Options', '${poll.numOptions}'),
          ]),
        ),
      ),
    );
  }
}
