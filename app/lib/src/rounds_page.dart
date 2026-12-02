import 'dart:async';

import 'package:material_ui/material_ui.dart';

import 'crisp_server.dart';
import 'submissions.dart';
import 'ui/errors.dart';
import 'ui/format.dart';
import 'ui/round_status.dart';
import 'ui/theme.dart';
import 'ui/widgets.dart';
import 'vote_flow.dart';
import 'vote_page.dart';

/// Every CRISP round the server knows, newest first. The newest rounds load first and older ones on demand; each row reads Sepolia only
/// for its own status.
class RoundsPage extends StatefulWidget {
  const RoundsPage({super.key, required this.flow, required this.server});

  final VoteFlow flow;
  final CrispServer server;

  @override
  State<RoundsPage> createState() => _RoundsPageState();
}

class _RoundsPageState extends State<RoundsPage> {
  static const _pageSize = 8;

  List<RoundListItem>? _rounds;
  final _summaries = <BigInt, RoundSummary>{};
  final _submissions = <BigInt, Submission?>{};
  int _shown = _pageSize;
  Object? _error;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    try {
      final rounds = await widget.server.allRounds();
      if (!mounted) return;
      setState(() {
        _rounds = rounds;
        _error = null;
      });
      await _loadShown();
    } catch (e) {
      debugPrint('rounds: load failed: $e');
      if (mounted) setState(() => _error = e);
    }
  }

  Future<void> _loadShown() async {
    final rounds = _rounds;
    if (rounds == null) return;
    await Future.wait(rounds.take(_shown).map((round) async {
      try {
        final summary = await widget.flow.summary(round.e3Id);
        final submission = await widget.flow.store.read(round.e3Id.toString());
        if (mounted) {
          setState(() {
            _summaries[round.e3Id] = summary;
            _submissions[round.e3Id] = submission;
          });
        }
      } catch (e) {
        debugPrint('rounds: ${round.e3Id} failed: $e');
      }
    }));
  }

  Future<void> _more() async {
    setState(() => _shown += _pageSize);
    await _loadShown();
  }

  @override
  Widget build(BuildContext context) {
    final rounds = _rounds;
    final shown = rounds?.take(_shown).toList() ?? const <RoundListItem>[];
    return Scaffold(
      body: PageFrame(
        onRefresh: _load,
        children: [
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(onPressed: () => Navigator.of(context).maybePop(), icon: const Icon(Icons.arrow_back, size: 18), label: const Text('Vote')),
          ),
          const PageTitle('Rounds', subtitle: 'Every round the server knows'),
          if (_error != null) ...[
            Notice(error: UiError('Could not load the rounds', describeError(_error!).message, detail: describeError(_error!).detail), onRetry: _load),
            const SizedBox(height: 12),
          ],
          if (rounds == null && _error == null) const Panel(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [Skeleton(width: 200, height: 20), SizedBox(height: 10), Skeleton(height: 14)])),
          if (rounds != null && rounds.isEmpty) const Panel(child: Text('The server has no rounds yet.', style: AppText.bodyMuted)),
          for (var i = 0; i < shown.length; i++) ...[
            if (i > 0) const SizedBox(height: 12),
            _RoundRow(
              round: shown[i],
              summary: _summaries[shown[i].e3Id],
              submission: _submissions[shown[i].e3Id],
              current: i == 0,
              onTap: () async {
                await Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => Scaffold(body: VotePage(e3Id: shown[i].e3Id))));
                unawaited(_loadShown());
              },
            ),
          ],
          if (rounds != null && rounds.length > _shown) ...[
            const SizedBox(height: 12),
            AppButton(label: 'Show older rounds (${rounds.length - _shown})', kind: ButtonKind.outline, onPressed: _more),
          ],
        ],
      ),
    );
  }
}

class _RoundRow extends StatelessWidget {
  const _RoundRow({required this.round, required this.summary, required this.submission, required this.current, required this.onTap});

  final RoundListItem round;
  final RoundSummary? summary;
  final Submission? submission;
  final bool current;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final s = summary;
    final phase = s == null ? null : roundPhaseOf(s.stage, start: s.start, deadline: s.deadline, now: s.now);
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final live = phase == null ? null : roundPhaseOf(s!.stage, start: s.start, deadline: s.deadline, now: now);
    final result = round.tally.isEmpty ? null : [for (var i = 0; i < round.tally.length; i++) '${optionLabel(i, round.tally.length)} ${round.tally[i]}'].join(' · ');
    return Semantics(
      button: true,
      label: 'Round ${shorten(round.e3Id.toString(), head: 6, tail: 4)}',
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: onTap,
        child: Panel(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
              Expanded(
                child: Wrap(spacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
                  Meta(current ? 'Current round' : 'Round'),
                  Text(shorten(round.e3Id.toString(), head: 6, tail: 4), style: AppText.monoMeta.copyWith(color: AppColors.ink)),
                ]),
              ),
              const SizedBox(width: 8),
              if (live == null) const Skeleton(width: 70, height: 22) else _pill(live),
            ]),
            const SizedBox(height: 10),
            if (s == null) const Skeleton(width: 180) else Text(_line(live!, s, now), style: AppText.body),
            const SizedBox(height: 4),
            Meta(s == null ? '' : '${formatLocal(s.start)} to ${formatLocal(s.end)}'),
            if (result != null) ...[
              const SizedBox(height: 4),
              Text('Result: $result', style: AppText.body.copyWith(fontWeight: FontWeight.w600)),
            ],
            if (submission != null) ...[
              const SizedBox(height: 4),
              Meta('You voted ${optionLabel(submission!.option, round.tally.isEmpty ? 2 : round.tally.length)} from this phone'),
            ],
          ]),
        ),
      ),
    );
  }

  String _line(RoundPhase phase, RoundSummary s, int now) => switch (phase) {
        RoundPhase.waitingForKey => 'Waiting for the committee key',
        RoundPhase.notOpen => 'Opens ${formatLocal(s.start)}',
        RoundPhase.open => 'Open, ${formatDuration(Duration(seconds: s.end - now))} left',
        RoundPhase.closed => 'Closed',
        RoundPhase.tallied => 'Tallied',
        RoundPhase.failed => 'Failed',
      };

  Widget _pill(RoundPhase phase) => switch (phase) {
        RoundPhase.open => const StatusPill('Open', color: AppColors.green, background: AppColors.greenSoft),
        RoundPhase.waitingForKey => const StatusPill('Waiting for key', color: AppColors.warning, background: AppColors.warningSoft),
        RoundPhase.notOpen => const StatusPill('Not open yet', color: AppColors.warning, background: AppColors.warningSoft),
        RoundPhase.closed => const StatusPill('Closed', color: AppColors.muted, background: AppColors.chrome),
        RoundPhase.tallied => const StatusPill('Tallied', color: AppColors.ink, background: AppColors.chrome),
        RoundPhase.failed => const StatusPill('Failed', color: AppColors.negative, background: AppColors.negativeSoft),
      };
}
