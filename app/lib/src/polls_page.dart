import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'aztec/aztec_polls.dart';
import 'aztec/poll_models.dart';
import 'poll_detail_page.dart';
import 'ui/errors.dart';
import 'ui/poll_widgets.dart';
import 'ui/theme.dart';
import 'ui/widgets.dart';

/// The Aztec polls: the poll board on Sepolia lists them, each collects its ballots privately on Aztec. A voter registers once with a
/// passport (ZKPassport) and votes from the phone, which makes every proof natively.
class PollsPage extends StatefulWidget {
  const PollsPage({super.key, required this.polls});

  final AztecPolls polls;

  @override
  State<PollsPage> createState() => _PollsPageState();
}

class _PollsPageState extends State<PollsPage> {
  static const _pageSize = 6;

  List<BigInt>? _ids;
  final _polls = <BigInt, Poll>{};
  int _shown = _pageSize;
  Object? _error;
  bool _loadingMore = false;
  bool _openedFirst = false;
  Timer? _refresh;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
    _refresh = Timer.periodic(const Duration(seconds: 30), (_) => _load());
  }

  @override
  void dispose() {
    _refresh?.cancel();
    super.dispose();
  }

  /// The ids of every round, then the details of the ones on screen: the newest rounds first, more on demand.
  Future<void> _load() async {
    try {
      final ids = await widget.polls.roundIds();
      if (!mounted) return;
      setState(() {
        _ids = ids;
        _error = null;
      });
      await _loadShown();
      // `--dart-define=OPEN_FIRST_POLL=1` opens the newest poll at launch (screenshots, simulator tests).
      if (const bool.fromEnvironment('OPEN_FIRST_POLL') && !_openedFirst && ids.isNotEmpty && _polls[ids.first] != null && mounted) {
        _openedFirst = true;
        unawaited(Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => PollDetailPage(polls: widget.polls, poll: _polls[ids.first]!))));
      }
    } catch (e) {
      debugPrint('polls: load failed: $e');
      if (mounted) setState(() => _error = e);
    }
  }

  Future<void> _loadShown() async {
    final ids = _ids;
    if (ids == null) return;
    final wanted = ids.take(_shown).toList();
    final loaded = await Future.wait(wanted.map((id) => widget.polls.loadRound(id).then<Poll?>((p) => p).catchError((Object e) {
          debugPrint('polls: round $id failed: $e');
          return null;
        })));
    if (!mounted) return;
    setState(() {
      for (final poll in loaded) {
        if (poll != null) _polls[poll.e3Id] = poll;
      }
    });
  }

  Future<void> _more() async {
    setState(() {
      _shown += _pageSize;
      _loadingMore = true;
    });
    await _loadShown();
    if (mounted) setState(() => _loadingMore = false);
  }

  int get _now => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  @override
  Widget build(BuildContext context) {
    final ids = _ids;
    final shown = ids?.take(_shown).toList() ?? const <BigInt>[];
    return PageFrame(
      onRefresh: _load,
      children: [
        const PageTitle('Polls', subtitle: 'Private polls on Aztec'),
        if (_error != null) ...[
          Notice(error: _errorFor(_error!), onRetry: _load),
          const SizedBox(height: 12),
        ],
        if (ids == null && _error == null) const _ListSkeleton(),
        if (ids != null && ids.isEmpty)
          const Panel(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('No polls yet', style: AppText.headline),
              SizedBox(height: 4),
              Text('There is no poll. Pull down to refresh.', style: AppText.bodyMuted),
            ]),
          ),
        for (var i = 0; i < shown.length; i++) ...[
          if (i > 0) const SizedBox(height: 12),
          if (_polls[shown[i]] case final poll?)
            PollListItem(
              poll: poll,
              now: _now,
              current: i == 0,
              onTap: () async {
                await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => PollDetailPage(polls: widget.polls, poll: poll)));
                unawaited(_load());
              },
            )
          else
            const _ListSkeleton(),
        ],
        if (ids != null && ids.length > _shown) ...[
          const SizedBox(height: 12),
          AppButton(label: _loadingMore ? 'Loading…' : 'Show older rounds (${ids.length - _shown})', kind: ButtonKind.outline, onPressed: _loadingMore ? null : _more),
        ],
        const SizedBox(height: 16),
        const Meta('A poll takes your vote on Aztec. Register once with a passport; the poll never learns who you are.'),
      ],
    );
  }

  UiError _errorFor(Object error) {
    final described = describeError(error);
    return UiError('Could not load the polls', described.message, tone: described.tone, detail: described.detail);
  }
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
