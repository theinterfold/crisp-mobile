import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'aztec/aztec_polls.dart';
import 'aztec/poll_models.dart';
import 'diagnostic_panel.dart';
import 'poll_detail_page.dart';
import 'poll_filter.dart';
import 'ui/errors.dart';
import 'ui/format.dart';
import 'ui/poll_widgets.dart';
import 'ui/theme.dart';
import 'ui/widgets.dart';

/// The home of the app: the polls of the poll board of the build's network (Sepolia or Ethereum mainnet), open ones first, then upcoming, then past. Each
/// collects its ballots privately on Aztec. A voter registers once with a passport (ZKPassport) and votes from the phone, which makes every
/// proof natively.
class PollsPage extends StatefulWidget {
  const PollsPage({super.key, required this.polls});

  final AztecPolls polls;

  @override
  State<PollsPage> createState() => _PollsPageState();
}

class _PollsPageState extends State<PollsPage> {
  static const _pastPageSize = 6;

  List<BigInt>? _ids;
  final _polls = <BigInt, Poll>{};
  int _pastShown = _pastPageSize;
  PollFilter _filter = PollFilter.all;
  Object? _error;
  bool _openedFirst = false;
  Timer? _refresh;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
    // Not while another page covers the list: each refresh is a burst of engine calls.
    _refresh = Timer.periodic(const Duration(seconds: 30), (_) {
      if (mounted && ModalRoute.of(context)?.isCurrent != false) unawaited(_load());
    });
  }

  @override
  void dispose() {
    _refresh?.cancel();
    super.dispose();
  }

  /// The ids of the board's polls, then the details of every one: the groups (open, upcoming, past) need each poll's stage and window.
  Future<void> _load() async {
    try {
      final ids = await widget.polls.roundIds();
      if (!mounted) return;
      setState(() {
        _ids = ids;
        _error = null;
      });
      final loaded = await Future.wait(ids.map((id) => widget.polls.loadRound(id).then<Poll?>((p) => p).catchError((Object e) {
            debugPrint('polls: round $id failed: $e');
            return null;
          })));
      if (!mounted) return;
      setState(() {
        for (final poll in loaded) {
          if (poll != null) _polls[poll.e3Id] = poll;
        }
      });
      // `--dart-define=OPEN_FIRST_POLL=1` opens the first poll of the list at launch (screenshots, simulator tests).
      final first = _open().firstOrNull ?? _upcoming().firstOrNull ?? _past().firstOrNull;
      if (const bool.fromEnvironment('OPEN_FIRST_POLL') && !_openedFirst && first != null && mounted) {
        _openedFirst = true;
        unawaited(Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => PollDetailPage(polls: widget.polls, poll: first))));
      }
    } catch (e) {
      debugPrint('polls: load failed: $e');
      if (mounted) setState(() => _error = e);
    }
  }

  /// Polls taking ballots now, the ones closing first on top.
  List<Poll> _open() => _polls.values.where((p) => p.phase(_now, null) == PollPhase.open && _filter.matches(PollPhase.open)).toList()..sort((a, b) => a.closesAt.compareTo(b.closesAt));

  /// Polls not open yet (scheduled, or waiting for their committee key), the ones opening first on top.
  List<Poll> _upcoming() => _polls.values
      .where((p) => const {PollPhase.scheduled, PollPhase.preparing}.contains(p.phase(_now, null)) && _filter.matches(p.phase(_now, null)))
      .toList()
    ..sort((a, b) => a.opensAt.compareTo(b.opensAt));

  /// Polls that are over, the most recent on top.
  List<Poll> _past() => _polls.values
      .where((p) => !const {PollPhase.open, PollPhase.scheduled, PollPhase.preparing}.contains(p.phase(_now, null)) && _filter.matches(p.phase(_now, null)))
      .toList()
    ..sort((a, b) => b.closesAt.compareTo(a.closesAt));

  int get _now => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  Widget _item(Poll poll) => PollListItem(
        poll: poll,
        now: _now,
        onTap: () async {
          await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => PollDetailPage(polls: widget.polls, poll: poll)));
          unawaited(_load());
        },
      );

  List<Widget> _group(String title, List<Poll> polls) => [
        const SizedBox(height: 12),
        Semantics(header: true, child: Text(title.toUpperCase(), style: AppText.eyebrow)),
        const SizedBox(height: 10),
        for (var i = 0; i < polls.length; i++) ...[
          if (i > 0) const SizedBox(height: 12),
          _item(polls[i]),
        ],
      ];

  @override
  Widget build(BuildContext context) {
    final ids = _ids;
    final loaded = ids != null && _polls.length == ids.length;
    final open = _open();
    final upcoming = _upcoming();
    final past = _past();
    final shownPast = past.take(_pastShown).toList();
    return PageFrame(
      onRefresh: _load,
      children: [
        const PageTitle(
          'Polls',
          eyebrow: 'CRISP Signal',
          subtitle: 'Secret-ballot signalling with verified eligibility. Each eligible passport or national ID counts for one encrypted vote; only the final tally is ever decrypted.',
        ),
        // Debug builds only (`--dart-define=DIAG_ACTION=true`): an empty Aztec transaction through the background and resume machinery.
        // Hidden where our CrispFpc pays: it sponsors only registrations and ballots, so the engine refuses the empty transaction.
        if (const bool.fromEnvironment('DIAG_ACTION') && widget.polls.config.feeFpc == null) ...[
          DiagnosticPanel(polls: widget.polls),
          const SizedBox(height: 16),
        ],
        if (_error != null) ...[
          Notice(error: _errorFor(_error!), onRetry: _load),
          const SizedBox(height: 12),
        ],
        if (ids == null && _error == null) const _ListSkeleton(),
        if (ids != null && !loaded && _polls.isEmpty && _error == null) const _ListSkeleton(),
        if (ids != null && (loaded || _polls.isNotEmpty)) ...[
          _FilterChips(
            selected: _filter,
            counts: PollFilter.counts(_polls.values.map((p) => p.phase(_now, null))),
            onSelected: (filter) => setState(() {
              _filter = filter;
              _pastShown = _pastPageSize;
            }),
          ),
          if (_filter != PollFilter.all && open.isEmpty && upcoming.isEmpty && past.isEmpty)
            Panel(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 40),
              child: Column(children: [
                Semantics(header: true, child: Text(_filter.emptyText, style: AppText.headline, textAlign: TextAlign.center)),
                const SizedBox(height: 8),
                const Text('Try another filter.', style: AppText.bodyMuted, textAlign: TextAlign.center),
              ]),
            ),
          if (open.isNotEmpty) ..._group('Open now', open),
          if (open.isEmpty && (_filter == PollFilter.all || _filter == PollFilter.open))
            Panel(
              padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 40),
              child: Column(children: [
                Semantics(header: true, child: const Text('No open poll right now', style: AppText.headline, textAlign: TextAlign.center)),
                const SizedBox(height: 8),
                Text(
                  upcoming.isEmpty ? 'There is no poll to vote in at the moment. Pull down to refresh.' : 'The next poll opens ${formatLocal(upcoming.first.opensAt)}.',
                  style: AppText.bodyMuted,
                  textAlign: TextAlign.center,
                ),
              ]),
            ),
          if (upcoming.isNotEmpty) ..._group('Upcoming', upcoming),
          if (past.isNotEmpty) ...[
            ..._group('Past', shownPast),
            if (past.length > _pastShown) ...[
              const SizedBox(height: 12),
              AppButton(label: 'Show older polls (${past.length - _pastShown})', kind: ButtonKind.outline, onPressed: () => setState(() => _pastShown += _pastPageSize)),
            ],
          ],
        ],
        const SizedBox(height: 24),
        const Meta('A poll takes your vote on Aztec. Register once with a passport; the proof does not reveal the underlying identity document.'),
        const SizedBox(height: 8),
        const Wrap(spacing: 20, children: [
          TextLink('How it works', url: SiteLinks.howItWorks),
          TextLink('FAQ', url: SiteLinks.faq),
          TextLink('Contact', url: SiteLinks.contact),
        ]),
      ],
    );
  }

  UiError _errorFor(Object error) {
    final described = describeError(error);
    return UiError('Could not load the polls', described.message, tone: described.tone, detail: described.detail);
  }
}

/// The status filters above the list, scrolling sideways in their own row.
class _FilterChips extends StatelessWidget {
  const _FilterChips({required this.selected, required this.counts, required this.onSelected});

  final PollFilter selected;
  final Map<PollFilter, int> counts;
  final ValueChanged<PollFilter> onSelected;

  @override
  Widget build(BuildContext context) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(children: [
          for (final filter in PollFilter.values)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Semantics(
                button: true,
                selected: filter == selected,
                label: '${filter.label}, ${counts[filter]}',
                excludeSemantics: true,
                child: GestureDetector(
                  behavior: HitTestBehavior.opaque,
                  onTap: () => onSelected(filter),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 44),
                    child: Center(
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: filter == selected ? AppColors.ink : AppColors.paper,
                          borderRadius: BorderRadius.circular(999),
                          border: Border.all(color: filter == selected ? AppColors.ink : AppColors.stroke),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                          child: Text(
                            '${filter.label} ${counts[filter]}',
                            style: AppText.meta.copyWith(color: filter == selected ? AppColors.paper : AppColors.muted),
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ]),
      );
}

class _ListSkeleton extends StatelessWidget {
  const _ListSkeleton();

  @override
  Widget build(BuildContext context) => const Panel(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Skeleton(width: 90, height: 12),
          SizedBox(height: 18),
          Skeleton(width: 220, height: 24),
          SizedBox(height: 10),
          Skeleton(height: 14),
          SizedBox(height: 10),
          Skeleton(width: 160, height: 14),
        ]),
      );
}
