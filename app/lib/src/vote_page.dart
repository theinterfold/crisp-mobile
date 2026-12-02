import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'config.dart';
import 'crisp_chain.dart';
import 'crisp_server.dart';
import 'eth_rpc.dart';
import 'rust/api/crisp.dart' show VoterKey;
import 'rounds_page.dart';
import 'submissions.dart';
import 'ui/about_sheet.dart';
import 'ui/ballot_panel.dart';
import 'ui/errors.dart';
import 'ui/format.dart';
import 'ui/option_list.dart';
import 'ui/round_card.dart';
import 'ui/round_status.dart';
import 'ui/tally_card.dart';
import 'ui/theme.dart';
import 'ui/voter_row.dart';
import 'ui/widgets.dart';
import 'vote_flow.dart';
import 'voter_key.dart';

/// Vote in the current CRISP round on Sepolia: the voter key lives in the OS keystore, every proof
/// is made on this phone, and the CRISP server relays the ballot (no gas for the voter).
class VotePage extends StatefulWidget {
  /// Without [e3Id] the page follows the server's current round. With one it shows that round, from the rounds list.
  const VotePage({super.key, this.e3Id});

  final BigInt? e3Id;

  @override
  State<VotePage> createState() => _VotePageState();
}

class _VotePageState extends State<VotePage> {
  static const _config = CrispConfig();
  final _keys = VoterKeyStore();
  late final VoteFlow _flow = VoteFlow(
    config: _config,
    server: CrispServer(_config.serverUrl),
    chain: CrispChain(_config, EthRpc(_config.rpcUrl)),
  );

  VoterKey? _voter;
  RoundView? _round;
  DateTime _roundLoadedAt = DateTime.now();
  bool _noRound = false;
  Object? _loadError;
  Timer? _refresh;

  int? _selected;
  bool _casting = false;
  final _elapsed = Stopwatch();
  final _stepStarts = List<Duration?>.filled(proveSteps.length, null);
  int _activeStep = 0;
  String _stepDetail = '';

  /// The round the steps on screen belong to; they are only shown for a ballot made in this session.
  BigInt? _sessionRound;
  UiError? _castError;
  int? _lastOption;
  final _panelKey = GlobalKey();

  Submission? _submission;
  BallotTracking? _tracking;
  String? _trackingError;
  List<BigInt>? _tally;

  @override
  void initState() {
    super.initState();
    _start();
    // `--dart-define=OPEN_ROUNDS=true` opens the rounds list at launch (screenshots, simulator tests).
    if (const bool.fromEnvironment('OPEN_ROUNDS') && widget.e3Id == null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => RoundsPage(flow: _flow, server: _flow.server)));
      });
    }
  }

  @override
  void dispose() {
    _refresh?.cancel();
    super.dispose();
  }

  Future<void> _start() async {
    try {
      final voter = await _keys.loadOrCreate();
      setState(() => _voter = voter);
      debugPrint('voter address ${voter.address}');
    } catch (e) {
      setState(() => _loadError = 'Could not open the voter key: $e');
      return;
    }
    await _reload();
    _refresh = Timer.periodic(const Duration(seconds: 15), (_) => _reload());
  }

  Future<void> _reload() async {
    final voter = _voter;
    if (voter == null || _casting) return;
    try {
      final round = await _flow.loadRound(voter.address, e3Id: widget.e3Id);
      final submission = round == null ? null : await _flow.store.read(round.e3Id.toString());
      List<BigInt>? tally;
      if (round != null && round.finished) tally = await _flow.tally(round.e3Id);
      if (!mounted) return;
      setState(() {
        _round = round;
        _roundLoadedAt = DateTime.now();
        _noRound = round == null;
        _loadError = null;
        _submission = submission;
        _tally = tally;
        if (_sessionRound != round?.e3Id) _sessionRound = null;
      });
      if (submission != null) await _track(submission);
    } catch (e) {
      debugPrint('reload failed: $e');
      if (mounted) setState(() => _loadError = e);
    }
  }

  Future<void> _track(Submission submission) async {
    try {
      final tracking = await _flow.track(submission);
      debugPrint('ballot ${submission.e3Id}: job ${tracking.availability?.status}, tx ${submission.txHash}, '
          'receipt ${tracking.txStatus}, selection ${tracking.selection?.status}');
      if (mounted) {
        setState(() {
          _tracking = tracking;
          _trackingError = null;
        });
      }
    } catch (e) {
      if (mounted) setState(() => _trackingError = '$e');
    }
  }

  Future<void> _cast(int option) async {
    final round = _round;
    final voter = _voter;
    if (round == null || voter == null) return;
    setState(() {
      _casting = true;
      _castError = null;
      _lastOption = option;
      _sessionRound = round.e3Id;
      _tracking = null;
      _activeStep = 0;
      _stepDetail = 'Starting';
      _stepStarts.fillRange(0, _stepStarts.length, null);
      _stepStarts[0] = Duration.zero;
    });
    _elapsed
      ..reset()
      ..start();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final panel = _panelKey.currentContext;
      if (panel != null) Scrollable.ensureVisible(panel, duration: const Duration(milliseconds: 250), curve: Curves.easeOut, alignment: 0.05);
    });
    try {
      final sent = await _flow.castVote(
        round: round,
        voter: voter,
        option: option,
        onProgress: (p) {
          debugPrint('vote ${p.step}/${p.total}: ${p.label} (${_elapsed.elapsed.inSeconds}s)');
          if (!mounted) return;
          setState(() {
            _activeStep = proveStepOf(p.step);
            _stepStarts[_activeStep] ??= _elapsed.elapsed;
            _stepDetail = p.label;
          });
        },
      );
      debugPrint('ballot sent: job ${sent.status.jobId}, status ${sent.status.status}, tx ${sent.status.txHash}, '
          'proof ${sent.timings.totalMs} ms');
      HapticFeedback.mediumImpact();
      if (mounted) {
        setState(() {
          _submission = sent.submission;
          _selected = null;
        });
      }
    } catch (e) {
      debugPrint('vote failed: $e');
      if (mounted) {
        final error = describeError(e);
        setState(() {
          _sessionRound = null;
          _castError = UiError(
            error.title,
            '${error.message}\n\nStopped at: ${proveSteps[_activeStep]}.',
            tone: error.tone,
            detail: error.detail,
          );
        });
      }
    } finally {
      _elapsed.stop();
      if (mounted) setState(() => _casting = false);
    }
    await _reload();
  }

  @override
  Widget build(BuildContext context) {
    final round = _round;
    return PageFrame(
      onRefresh: _reload,
      children: [
        if (widget.e3Id != null)
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: _casting ? null : () => Navigator.of(context).maybePop(),
              icon: const Icon(Icons.arrow_back, size: 18),
              label: const Text('Rounds'),
            ),
          ),
        PageTitle(
          widget.e3Id == null ? 'Vote' : 'Round',
          subtitle: widget.e3Id == null ? 'Private voting in CRISP rounds' : 'Round ${shorten(widget.e3Id.toString(), head: 6, tail: 4)}',
          trailing: widget.e3Id != null
              ? null
              : Row(mainAxisSize: MainAxisSize.min, children: [
                  IconButton(
                    tooltip: 'All rounds',
                    icon: const Icon(Icons.format_list_bulleted),
                    onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => RoundsPage(flow: _flow, server: _flow.server))),
                  ),
                  IconButton(
                    tooltip: 'About CRISP',
                    icon: const Icon(Icons.info_outline),
                    onPressed: () => showAboutSheet(context, voterAddress: _voter?.address, config: _config),
                  ),
                ]),
        ),
        if (_loadError != null) ...[
          Notice(error: _loadErrorFor(_loadError!), onRetry: _reload),
          const SizedBox(height: 12),
        ],
        if (round != null)
          RoundCard(round: round, now: _chainNow(round))
        else if (_noRound)
          const Panel(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text('No round right now', style: AppText.headline),
              SizedBox(height: 4),
              Text('The server has no current round. Pull down to refresh.', style: AppText.bodyMuted),
            ]),
          )
        else if (_loadError == null)
          const _RoundSkeleton(),
        if (round != null || _noRound || _loadError == null) const SizedBox(height: 12),
        VoterRow(address: _voter?.address),
        if (round != null) ..._roundBody(round),
      ],
    );
  }

  UiError _loadErrorFor(Object error) {
    final described = describeError(error);
    return UiError('Could not load the round', described.message, tone: described.tone, detail: described.detail);
  }

  int _chainNow(RoundView round) => round.now + DateTime.now().difference(_roundLoadedAt).inSeconds;

  List<Widget> _roundBody(RoundView round) {
    final phase = roundPhase(round, _chainNow(round));
    final options = round.server?.numOptions ?? 2;
    final submission = _submission;
    final inSession = _sessionRound == round.e3Id;
    final tally = _tally;
    final canVote = round.acceptingInputs && round.eligible && !_casting;
    final votingOpen = phase == RoundPhase.open || phase == RoundPhase.notOpen || phase == RoundPhase.waitingForKey;
    return [
      if (tally != null) ...[
        const SizedBox(height: 12),
        TallyCard(tally: tally, mine: submission?.option),
      ],
      if (_casting || submission != null) ...[
        SizedBox(key: _panelKey, height: 12),
        BallotPanel(
          casting: _casting,
          progress: inSession ? ProvingProgress(active: _activeStep, detail: _stepDetail, startedAt: List.of(_stepStarts), clock: _elapsed) : null,
          submission: submission,
          tracking: _tracking,
          trackingError: _trackingError,
          txUrl: _config.txUrl,
          optionLabel: submission == null ? '' : optionLabel(submission.option, options),
        ),
      ],
      if (_castError != null) ...[
        const SizedBox(height: 12),
        Notice(error: _castError!, onRetry: _lastOption == null ? null : () => _cast(_lastOption!)),
      ],
      if (votingOpen && !_casting) ...[
        const SizedBox(height: 24),
        Semantics(header: true, child: Text(submission == null ? 'Cast your vote' : 'Change your vote', style: AppText.panel)),
        const SizedBox(height: 4),
        Text(
          submission == null ? 'Pick one option. You can change it while voting is open.' : 'Your last ballot counts. Pick an option to replace it.',
          style: AppText.bodyMuted,
        ),
        const SizedBox(height: 12),
        if (!round.eligible) ...[
          Notice(
            error: describeError(VoteBlocked('This voter is not in the census of the round.')),
            extra: AppButton(
              label: 'Copy voter address',
              icon: Icons.content_copy_outlined,
              kind: ButtonKind.outline,
              onPressed: _voter == null ? null : () => copyText(context, _voter!.address, 'Copied the voter address'),
            ),
          ),
          const SizedBox(height: 12),
        ],
        OptionList(
          count: options,
          selected: _selected,
          enabled: canVote,
          onSelected: (i) => setState(() => _selected = i),
        ),
        const SizedBox(height: 16),
        AppButton(
          label: 'Cast private vote',
          icon: Icons.lock_outline,
          kind: ButtonKind.green,
          onPressed: canVote && _selected != null ? () => _cast(_selected!) : null,
        ),
        const SizedBox(height: 10),
        Text(_hint(round, canVote), style: AppText.meta, textAlign: TextAlign.center),
      ],
    ];
  }

  String _hint(RoundView round, bool canVote) {
    if (canVote) {
      return _selected == null
          ? 'Choose an option to continue.'
          : 'Your phone encrypts and proves your vote, about 30 seconds. Your choice stays secret.';
    }
    if (!round.eligible) return 'This voter key cannot vote in this round.';
    if (round.stage != 'KeyPublished') return 'Voting starts once the committee has published the key.';
    return round.now < round.e3.inputWindowStart ? 'Voting has not opened yet.' : 'Voting is closed.';
  }
}

/// What the round card shows while the first load runs.
class _RoundSkeleton extends StatelessWidget {
  const _RoundSkeleton();

  @override
  Widget build(BuildContext context) => const Panel(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Skeleton(width: 90, height: 12),
          SizedBox(height: 18),
          Skeleton(width: 200, height: 24),
          SizedBox(height: 10),
          Skeleton(height: 14),
          SizedBox(height: 18),
          Skeleton(height: 14),
          SizedBox(height: 10),
          Skeleton(height: 14),
        ]),
      );
}
