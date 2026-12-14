import 'aztec/poll_models.dart';

/// The status filters of the poll list, with the names of the web's list.
enum PollFilter {
  all('All', 'No polls yet'),
  open('Open', 'No open polls'),
  upcoming('Upcoming', 'No upcoming polls'),
  counting('Counting', 'No polls are being counted'),
  results('Results', 'No polls with results yet'),
  noBallots('No ballots', 'No polls closed without ballots'),
  failed('Failed', 'No failed polls');

  const PollFilter(this.label, this.emptyText);

  final String label;
  final String emptyText;

  bool matches(PollPhase phase) => switch (this) {
        PollFilter.all => true,
        PollFilter.open => phase == PollPhase.open,
        PollFilter.upcoming => phase == PollPhase.preparing || phase == PollPhase.scheduled,
        PollFilter.counting => phase == PollPhase.tallying || phase == PollPhase.decrypting,
        PollFilter.results => phase == PollPhase.finalResult,
        PollFilter.noBallots => phase == PollPhase.noBallots,
        PollFilter.failed => phase == PollPhase.failed || phase == PollPhase.stalled,
      };

  /// How many of the phases each filter lets through.
  static Map<PollFilter, int> counts(Iterable<PollPhase> phases) => {
        for (final filter in PollFilter.values) filter: phases.where(filter.matches).length,
      };
}
