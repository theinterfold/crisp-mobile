import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'config.dart';
import 'crisp_chain.dart';
import 'crisp_server.dart';
import 'eth_rpc.dart';
import 'rust/api/crisp.dart';
import 'submissions.dart';
import 'vote_flow.dart';
import 'voter_key.dart';

/// Vote in the current CRISP round on Sepolia: the voter key lives in the OS keystore, every proof
/// is made on this phone, and the CRISP server relays the ballot (no gas for the voter).
class VotePage extends StatefulWidget {
  const VotePage({super.key});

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
  bool _noRound = false;
  String? _loadError;
  Timer? _refresh;

  bool _casting = false;
  VoteProgress? _progress;
  final _elapsed = Stopwatch();
  String? _castError;

  Submission? _submission;
  BallotTracking? _tracking;
  String? _trackingError;
  List<BigInt>? _tally;

  @override
  void initState() {
    super.initState();
    _start();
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
      final round = await _flow.loadRound(voter.address);
      final submission = round == null ? null : await _flow.store.read(round.e3Id.toString());
      List<BigInt>? tally;
      if (round != null && round.finished) tally = await _flow.tally(round.e3Id);
      if (!mounted) return;
      setState(() {
        _round = round;
        _noRound = round == null;
        _loadError = null;
        _submission = submission;
        _tally = tally;
      });
      if (submission != null) await _track(submission);
    } catch (e) {
      debugPrint('reload failed: $e');
      if (mounted) setState(() => _loadError = '$e');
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
      _progress = const VoteProgress(0, VoteFlow.totalSteps, 'Starting');
    });
    _elapsed
      ..reset()
      ..start();
    try {
      final sent = await _flow.castVote(
        round: round,
        voter: voter,
        option: option,
        onProgress: (p) {
          debugPrint('vote ${p.step}/${p.total}: ${p.label} (${_elapsed.elapsed.inSeconds}s)');
          if (mounted) setState(() => _progress = p);
        },
      );
      debugPrint('ballot sent: job ${sent.status.jobId}, status ${sent.status.status}, tx ${sent.status.txHash}, '
          'proof ${sent.timings.totalMs} ms');
      if (mounted) setState(() => _submission = sent.submission);
    } catch (e) {
      debugPrint('vote failed: $e');
      if (mounted) setState(() => _castError = '$e');
    } finally {
      _elapsed.stop();
      if (mounted) setState(() => _casting = false);
    }
    await _reload();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
        appBar: AppBar(title: const Text('CRISP vote')),
        body: RefreshIndicator(
          onRefresh: _reload,
          child: ListView(padding: const EdgeInsets.all(16), children: [
            _voterCard(),
            const SizedBox(height: 12),
            _roundCard(),
            if (_round != null) ...[const SizedBox(height: 12), _voteCard(_round!)],
            if (_submission != null) ...[const SizedBox(height: 12), _submissionCard(_submission!)],
            if (_tally != null) ...[const SizedBox(height: 12), _resultCard()],
          ]),
        ),
      );

  Widget _voterCard() {
    final voter = _voter;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Voter', style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 4),
          SelectableText(voter?.address ?? '…', style: const TextStyle(fontFamily: 'monospace')),
          const SizedBox(height: 4),
          const Text('The key was generated on this phone and stays in its keystore. The server sends the '
              'ballot, so this address needs no ETH.'),
          if (voter != null)
            TextButton(onPressed: () => Clipboard.setData(ClipboardData(text: voter.address)), child: const Text('Copy address')),
        ]),
      ),
    );
  }

  Widget _roundCard() {
    final round = _round;
    final children = <Widget>[const Text('Round', style: TextStyle(fontWeight: FontWeight.w600)), const SizedBox(height: 4)];
    if (_loadError != null) {
      children.add(Text(_loadError!, style: TextStyle(color: Theme.of(context).colorScheme.error)));
    } else if (_noRound) {
      children.add(const Text('The server reports no current round. Pull down to refresh.'));
    } else if (round == null) {
      children.add(const LinearProgressIndicator());
    } else {
      final state = round.server;
      children.addAll([
        _line('Round id', shorten(round.e3Id.toString(), head: 8, tail: 6)),
        _line('Stage', round.stage),
        _line('Voting opens', _time(round.e3.inputWindowStart)),
        _line('Voting closes', round.commitmentDeadline == null ? '…' : _time(round.commitmentDeadline!)),
        _line('Server status', state?.status ?? 'not indexed yet'),
        if (state != null) _line('Ballots', '${state.voteCount}'),
        _line('Census', round.census == Census.merkle ? 'Merkle (token holders)' : 'On-chain voting power'),
        _line('You', round.eligible ? 'eligible (${round.balance})' : 'not eligible'),
      ]);
    }
    return Card(child: Padding(padding: const EdgeInsets.all(12), child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: children)));
  }

  Widget _voteCard(RoundView round) {
    final emojis = round.server?.emojis ?? const ['A', 'B'];
    final canVote = round.acceptingInputs && round.eligible && !_casting;
    final reason = !round.eligible
        ? 'This voter is not in the census of the round.'
        : round.acceptingInputs
            ? null
            : round.stage == 'KeyPublished'
                ? (round.now < round.e3.inputWindowStart ? 'Voting has not opened yet.' : 'Voting is closed.')
                : round.finished
                    ? 'The round has ended.'
                    : 'Waiting for the committee to publish the key (stage ${round.stage}).';
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Cast your vote', style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 8),
          Row(children: [
            for (var i = 0; i < 2; i++) ...[
              if (i > 0) const SizedBox(width: 12),
              Expanded(
                child: FilledButton(
                  onPressed: canVote ? () => _cast(i) : null,
                  child: Text('Option ${i + 1} ${emojis[i]}'),
                ),
              ),
            ],
          ]),
          if (reason != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(reason)),
          if (_casting && _progress != null) ...[
            const SizedBox(height: 12),
            LinearProgressIndicator(value: _progress!.fraction),
            const SizedBox(height: 4),
            Text('Step ${_progress!.step} of ${_progress!.total}: ${_progress!.label}'),
            const Text('Proving on this phone. Keep the app open.'),
          ],
          if (_castError != null) Padding(padding: const EdgeInsets.only(top: 8), child: Text(_castError!, style: TextStyle(color: Theme.of(context).colorScheme.error))),
        ]),
      ),
    );
  }

  Widget _submissionCard(Submission submission) {
    final tracking = _tracking;
    final txHash = submission.txHash;
    final selection = tracking?.selection;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Your ballot', style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 4),
          _line('Option', '${submission.option + 1}'),
          _line('Server job', tracking?.availability?.status ?? '…'),
          _line('Selection', selection == null ? '…' : '${selection.status}${selection.reason == null ? '' : ' (${selection.reason})'}'),
          _line('Sepolia', txHash == null ? 'waiting for the relay' : (tracking?.txStatus ?? 'pending')),
          if (txHash != null) ...[
            const SizedBox(height: 4),
            SelectableText(_config.txUrl(txHash), style: const TextStyle(fontFamily: 'monospace', fontSize: 12)),
            TextButton(onPressed: () => Clipboard.setData(ClipboardData(text: _config.txUrl(txHash))), child: const Text('Copy transaction link')),
          ],
          if (tracking?.availability?.message != null) Text(tracking!.availability!.message!),
          if (_trackingError != null) Text(_trackingError!, style: TextStyle(color: Theme.of(context).colorScheme.error)),
        ]),
      ),
    );
  }

  Widget _resultCard() {
    final emojis = _round?.server?.emojis ?? const ['A', 'B'];
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Result', style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 4),
          for (var i = 0; i < _tally!.length; i++) _line('Option ${i + 1} ${i < emojis.length ? emojis[i] : ''}', '${_tally![i]}'),
        ]),
      ),
    );
  }

  Widget _line(String label, String value) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 1),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          SizedBox(width: 120, child: Text(label)),
          Expanded(child: Text(value, style: const TextStyle(fontFamily: 'monospace'))),
        ]),
      );

  String _time(int unixSeconds) {
    final t = DateTime.fromMillisecondsSinceEpoch(unixSeconds * 1000).toLocal();
    String two(int n) => n.toString().padLeft(2, '0');
    return '${t.year}-${two(t.month)}-${two(t.day)} ${two(t.hour)}:${two(t.minute)}';
  }
}
