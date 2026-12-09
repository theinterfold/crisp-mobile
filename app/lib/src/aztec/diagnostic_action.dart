import 'dart:async';

import 'package:flutter/foundation.dart';

import 'aztec_polls.dart';
import 'aztec_store.dart';
import 'background_work.dart';
import 'engine.dart';
import 'pending_action.dart';

enum DiagnosticStep { connect, prove, confirm, done }

String diagnosticStepLabel(DiagnosticStep step) => switch (step) {
      DiagnosticStep.connect => 'Start the engine and the wallet',
      DiagnosticStep.prove => 'Simulate, prove (native ClientIVC) and send',
      DiagnosticStep.confirm => 'Wait for the block',
      DiagnosticStep.done => 'Included on Aztec',
    };

/// A real Aztec transaction that needs no registration (an empty call batch, fee paid by the SponsoredFPC): sync, simulate, native ClientIVC
/// proof, send, receipt. It runs through the same machinery as a vote (the background task or foreground service, the saved steps, the
/// resume after the engine or the app was stopped), so that machinery can be tried on a phone or an emulator that has no registered slot.
///
/// It is not part of the release UI: `--dart-define=DIAG_ACTION=true` shows its panel on the poll list, and `AUTO_DIAG=true` also starts it
/// once the engine is up (and resumes a saved one on every start either way).
class DiagnosticSession extends ChangeNotifier {
  DiagnosticSession(this._polls);

  static const pendingKey = 'diagnostic';

  final AztecPolls _polls;

  DiagnosticStep step = DiagnosticStep.connect;
  String detail = 'Starting';
  String? error;
  String? txHash;

  /// Carrying on from what the phone saved of an earlier run.
  bool resuming = false;
  final stopwatch = Stopwatch();
  final startedAt = <DiagnosticStep, Duration>{};

  bool get active => error == null && step != DiagnosticStep.done;

  late final _hold = ActionHold(title: 'Aztec test transaction', stepCount: DiagnosticStep.values.length);
  late final int _perfFrom = _polls.engine.perfLog.total;

  String get perfText => _polls.engine.perfLog.since(_perfFrom).join('\n');

  String get stepsText => [
        for (final s in DiagnosticStep.values)
          if (startedAt.containsKey(s)) '${diagnosticStepLabel(s)}: began at ${(startedAt[s]!.inMilliseconds / 1000).toStringAsFixed(1)} s',
        if (resuming) 'resumed from saved progress',
      ].join('\n');

  void _enter(DiagnosticStep next, String text) {
    step = next;
    detail = text;
    startedAt.putIfAbsent(next, () => stopwatch.elapsed);
    _hold.step(next.index, text);
    _polls.engine.trace('diagnostic: $text');
    notifyListeners();
  }

  static Future<bool> hasSaved(AztecPolls polls) async {
    final saved = await polls.pending.store.read(pendingKey);
    return saved != null && saved.kind == PendingKind.diagnostic;
  }

  Future<void> run() async {
    stopwatch.start();
    _perfFrom;
    await _hold.acquire(detail);
    try {
      for (var attempt = 1;; attempt++) {
        try {
          await _run();
          break;
        } on EngineRestarted catch (restarted) {
          if (attempt >= 3) rethrow;
          resuming = true;
          _polls.engine.trace('diagnostic: ${restarted.reason}; resuming from the saved step (attempt ${attempt + 1})');
        }
      }
    } catch (cause) {
      error = '$cause';
      await _hold.release(success: false);
      notifyListeners();
    } finally {
      stopwatch.stop();
    }
  }

  Future<void> _run() async {
    final polls = _polls;
    var saved = await polls.pending.store.read(pendingKey);
    if (saved != null && saved.kind != PendingKind.diagnostic) saved = null;
    if (saved != null) {
      resuming = true;
      polls.engine.trace('resume: diagnostic transaction at ${saved.phase.name}');
    }
    if (saved != null && saved.phase == PendingPhase.sent) {
      await _confirm(saved.txHash!);
      return;
    }

    _enter(DiagnosticStep.connect, saved == null ? 'Starting the engine and the wallet' : 'Resuming: starting the engine and the wallet');
    await polls.connect(onStep: (s) => _enter(DiagnosticStep.connect, s.text));

    if (saved != null && saved.phase == PendingPhase.txProven) {
      _enter(DiagnosticStep.prove, 'Resuming: asking the node whether it has the transaction');
      if (await polls.resumeProvenTx(saved) == TxResume.follow) {
        await _sent(saved, saved.txHash!);
        return;
      }
      polls.engine.trace('resume: the transaction cannot be mined any more; proving a new one');
    }

    final action = PendingAction(kind: PendingKind.diagnostic, key: pendingKey);
    await polls.pending.store.write(action);
    _enter(DiagnosticStep.prove, 'Simulating, proving and sending an empty transaction');
    final result = await polls.withTxCheckpoints(
      action,
      (actionId) => polls.engine.call('emptyTransaction', {'checkpoint': true, 'actionId': actionId}, const Duration(minutes: 30)),
      what: 'the test transaction',
      onWait: (earlier) => _enter(DiagnosticStep.prove, 'Waiting for $earlier to be sent'),
    );
    await _sent(action, result['txHash'] as String);
  }

  Future<void> _sent(PendingAction action, String hash) async {
    action.sentTx(hash);
    await _polls.pending.store.markSent(action, hash);
    await _confirm(hash);
  }

  Future<void> _confirm(String hash) async {
    txHash = hash;
    _enter(DiagnosticStep.confirm, 'Waiting for the transaction ${hash.substring(0, 10)}… to be in a block');
    final result = await _polls.awaitReceipt(hash);
    await _polls.pending.forget(pendingKey);
    if (result.outcome == VoteOutcome.included) {
      _enter(DiagnosticStep.done, 'Included in block ${result.blockNumber}');
      await _hold.release(success: true);
    } else {
      error = 'Aztec did not include the transaction: ${result.reason}';
      await _hold.release(success: false);
    }
    notifyListeners();
  }

  @override
  void dispose() {
    unawaited(_hold.release());
    super.dispose();
  }
}
