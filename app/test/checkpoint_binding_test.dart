import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:app/src/aztec/aztec_config.dart';
import 'package:app/src/aztec/aztec_polls.dart';
import 'package:app/src/aztec/aztec_store.dart';
import 'package:app/src/aztec/engine.dart';
import 'package:app/src/aztec/pending_action.dart';
import 'package:flutter_test/flutter_test.dart';

class _MemorySecrets implements PendingSecrets {
  final data = <String, Map<String, dynamic>>{};

  @override
  Future<void> delete(String key) async => data.remove(key);

  @override
  Future<Map<String, dynamic>?> read(String key) async => data[key];

  @override
  Future<void> write(String key, Map<String, dynamic> secrets) async => data[key] = jsonDecode(jsonEncode(secrets)) as Map<String, dynamic>;
}

/// An engine whose commands are answered by [handler]: no WebView.
class _FakeEngine extends AztecEngine {
  _FakeEngine() : super(const AztecPollConfig());

  Object? Function(String cmd, Map<String, dynamic> args) handler = (cmd, args) => throw StateError('unexpected $cmd');
  final calls = <String>[];

  @override
  Future<void> ensureStarted() async {}

  @override
  Future<Object?> callRaw(String cmd, [Map<String, dynamic> args = const {}, Duration timeout = const Duration(minutes: 5)]) async {
    calls.add(cmd);
    return switch (cmd) {
      'l1.deployment' => {'program': '0x1', 'interfold': '0x2', 'aztecContract': '0x3'},
      'init' => <String, dynamic>{},
      _ => handler(cmd, args),
    };
  }
}

ProvenTx _proven(String? actionId, {String hash = '0xaabbccddeeff', String tx = 'AAAA'}) => ProvenTx(txHash: hash, expiresAt: 4000000000, txBase64: tx, actionId: actionId);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final e3Id = BigInt.from(7);
  late Directory dir;
  late _FakeEngine engine;
  late _MemorySecrets secrets;
  late PendingActionStore store;
  late PendingActions pending;
  late PollMemoryStore memory;
  late AztecPolls polls;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('checkpoint_binding_test');
    engine = _FakeEngine();
    secrets = _MemorySecrets();
    store = PendingActionStore(directory: () async => dir);
    pending = PendingActions(store: store, secrets: secrets);
    memory = PollMemoryStore(directory: () async => dir);
    polls = AztecPolls(config: const AztecPollConfig(), engine: engine, pending: pending, memory: memory);
  });

  tearDown(() => dir.deleteSync(recursive: true));

  PendingAction ballot({PendingPhase phase = PendingPhase.staged, String? hash, String ciphertext = '0xa', PendingKind kind = PendingKind.vote}) =>
      PendingAction(kind: kind, key: '7', phase: phase, ciphertext: ciphertext, slot: '0xslot')
        ..txHash = hash
        ..txExpiresAt = hash == null ? null : 4000000000;

  Future<PendingAction> keep(PendingAction action, {Object option = 1, bool withTx = false}) async {
    await pending.save('7', {'option': option}, action);
    if (withTx) await store.writeTx('7', 'TXBYTES');
    return action;
  }

  group('a checkpoint is saved only for the action that produced it', () {
    test('the action that holds the queue gets its transaction and its hash, in one write', () async {
      final a = await keep(ballot());
      await polls.withTxCheckpoints(a, (actionId) async {
        await engine.onTxProven!(_proven(actionId));
      });
      final saved = (await store.read('7'))!;
      expect((saved.phase, saved.txHash, saved.txExpiresAt), (PendingPhase.txProven, '0xaabbccddeeff', 4000000000));
      expect(await store.readTx('7'), 'AAAA');
    });

    test('a late checkpoint of a command that timed out is not saved under the next action, and is refused', () async {
      final a = await keep(ballot());
      // A's command timed out in Dart; the worker still runs it and will post its checkpoint.
      await expectLater(polls.withTxCheckpoints(a, (_) async => throw TimeoutException('no answer')), throwsA(isA<TimeoutException>()));
      // The voter started another ballot meanwhile.
      final b = await keep(ballot(ciphertext: '0xb'), option: 2);
      await polls.withTxCheckpoints(b, (bId) async {
        await expectLater(engine.onTxProven!(_proven(a.id, hash: '0xa11a11a11a11')), throwsStateError, reason: 'refused: the worker is not acknowledged');
        final onDisk = (await store.read('7'))!;
        expect((onDisk.id, onDisk.txHash, onDisk.phase), (b.id, null, PendingPhase.staged));
        expect(await store.readTx('7'), isNull, reason: 'the late transaction never reaches the next action\'s files');
        // The next action\'s own checkpoint still goes through.
        await engine.onTxProven!(_proven(bId, hash: '0xb22b22b22b22', tx: 'BBBB'));
      });
      final onDisk = (await store.read('7'))!;
      expect((onDisk.id, onDisk.txHash), (b.id, '0xb22b22b22b22'));
      expect(await store.readTx('7'), 'BBBB');
    });

    test('a checkpoint of an action whose record was replaced while its command ran writes nothing', () async {
      final a = await keep(ballot());
      await polls.withTxCheckpoints(a, (actionId) async {
        // The record is replaced (a different option was chosen) while A's command is still running.
        final b = await keep(ballot(ciphertext: '0xb'), option: 2);
        await expectLater(engine.onTxProven!(_proven(actionId)), throwsStateError);
        final onDisk = (await store.read('7'))!;
        expect((onDisk.id, onDisk.txHash), (b.id, null));
        expect(await store.readTx('7'), isNull);
        expect(await pending.readSecrets(onDisk), {'option': 2});
      });
    });

    test('a checkpoint that names no action, or whose record is gone, is refused', () async {
      final a = await keep(ballot());
      await polls.withTxCheckpoints(a, (actionId) async {
        await expectLater(engine.onTxProven!(_proven(null)), throwsStateError);
        await pending.forget('7');
        await expectLater(engine.onTxProven!(_proven(actionId)), throwsStateError);
        expect(await store.readTx('7'), isNull);
      });
      expect(engine.onTxProven, isNull, reason: 'between commands nothing is saved');
    });
  });

  group('a registration receipt is for the registration', () {
    PendingAction registration({PendingPhase phase = PendingPhase.txProven, String? hash = '0xreg'}) =>
        PendingAction(kind: PendingKind.registration, key: '7', phase: phase)
          ..txHash = hash
          ..txExpiresAt = hash == null ? null : 4000000000;

    test('it removes its own record, its transaction and its proof', () async {
      final r = registration();
      await pending.save('7', {'proof': 'zk'}, r);
      await store.writeTx('7', 'REGTX');
      expect(await polls.settleRegistration('7', '0xreg'), isTrue);
      expect(await store.read('7'), isNull);
      expect(await store.readTx('7'), isNull);
      expect(secrets.data, isEmpty);
    });

    test('it never removes a ballot that began once the slot showed as registered', () async {
      await pending.save('7', {'proof': 'zk'}, registration());
      final b = ballot(phase: PendingPhase.txProven, hash: '0xballot');
      await pending.save('7', {'option': 1}, b);
      await store.writeTx('7', 'BALLOTTX');
      expect(await polls.settleRegistration('7', '0xreg'), isFalse);
      expect((await store.read('7'))?.id, b.id);
      expect(await store.readTx('7'), 'BALLOTTX');
      expect(await pending.readSecrets(b), {'option': 1});
    });

    test('a registration with another transaction is not settled by this receipt', () async {
      await pending.save('7', {'proof': 'zk'}, registration(hash: '0xother'));
      expect(await polls.settleRegistration('7', '0xreg'), isFalse);
      expect(await store.read('7'), isNotNull);
    });

    test('a failed receipt resets its own record to "proof kept", and leaves a ballot as it is', () async {
      await pending.save('7', {'proof': 'zk'}, registration());
      expect(await polls.reopenRegistration('7', '0xreg'), isTrue);
      final reset = (await store.read('7'))!;
      expect((reset.phase, reset.txHash, reset.txExpiresAt), (PendingPhase.proved, null, null));
      expect(secrets.data.length, 1, reason: 'the proof stays for the next attempt');

      final b = ballot(phase: PendingPhase.txProven, hash: '0xreg');
      await pending.save('7', {'option': 1}, b);
      expect(await polls.reopenRegistration('7', '0xreg'), isFalse);
      final onDisk = (await store.read('7'))!;
      expect((onDisk.id, onDisk.phase, onDisk.txHash), (b.id, PendingPhase.txProven, '0xreg'));
    });
  });

  group('a transaction whose send outcome is unknown is not discarded', () {
    Future<PendingAction> sentBallot() => keep(ballot(phase: PendingPhase.txProven, hash: '0xaa00bb11cc22'), withTx: true);

    Future<void> kept(PendingAction a) async {
      final onDisk = await store.read('7');
      expect(onDisk?.id, a.id);
      expect(onDisk?.txHash, '0xaa00bb11cc22');
      expect(await store.readTx('7'), 'TXBYTES');
      expect(await pending.readSecrets(a), {'option': 1});
    }

    test('the node does not say: the checkpoint is kept and the voter is told', () async {
      final a = await sentBallot();
      engine.handler = (cmd, args) => {'state': 'uncertain', 'error': 'Bad Gateway'};
      await expectLater(polls.discardPending(e3Id), throwsA(isA<PollBlocked>().having((e) => e.message, 'message', contains('does not say'))));
      await kept(a);
    });

    test('the node cannot be reached: the checkpoint is kept and the voter is told it is unknown', () async {
      final a = await sentBallot();
      engine.handler = (cmd, args) => throw StateError('network down');
      await expectLater(polls.discardPending(e3Id), throwsA(isA<PollBlocked>().having((e) => e.message, 'message', contains('not known whether'))));
      await kept(a);
    });

    test('the node has the transaction: it is followed, never replaced', () async {
      for (final state in ['known', 'sent']) {
        final a = await sentBallot();
        engine.handler = (cmd, args) => {'state': state};
        await expectLater(polls.discardPending(e3Id), throwsA(isA<PollBlocked>().having((e) => e.message, 'message', contains('with the Aztec node'))));
        await kept(a);
      }
    });

    test('only a transaction that can no longer be mined, or that the node refused, is discarded', () async {
      for (final state in ['expired', 'rejected']) {
        final a = await sentBallot();
        engine.handler = (cmd, args) => {'state': state};
        await polls.discardPending(e3Id);
        expect(await store.read('7'), isNull, reason: state);
        expect(await store.readTx('7'), isNull);
        expect(await pending.readSecrets(a), isNull);
      }
    });

    test('an action that was not proven yet has no transaction: it goes at once, without asking the node', () async {
      final a = await keep(ballot(phase: PendingPhase.staged));
      await polls.discardPending(e3Id);
      expect(await store.read('7'), isNull);
      expect(await pending.readSecrets(a), isNull);
      expect(engine.calls, isNot(contains('resumeTx')));
    });

    test('discarding one action never removes another that took its place', () async {
      final old = await keep(ballot(phase: PendingPhase.staged));
      final running = await keep(ballot(ciphertext: '0xrunning', phase: PendingPhase.txProven, hash: '0xaa00bb11cc22'), option: 2, withTx: true);
      await polls.discardPending(e3Id, actionId: old.id);
      expect((await store.read('7'))?.id, running.id);
      expect(await store.readTx('7'), 'TXBYTES');
      expect(await pending.readSecrets(running), {'option': 2});
      expect(engine.calls, isNot(contains('resumeTx')));
    });
  });

  group('a ballot the memory already settled is reconciled at any step', () {
    Future<void> settledInMemory(String hash) => memory.update(e3Id, (m) {
          m.recordVote(hash, 1, 0);
          m.settleVote(hash, VoteOutcome.included);
        });

    test('a record that stopped at "transaction proven" goes once its receipt is recorded', () async {
      final a = await keep(ballot(phase: PendingPhase.txProven, hash: '0xaa00bb11cc22'), withTx: true);
      await settledInMemory('0xaa00bb11cc22');
      expect(await polls.resumeConfirmations(e3Id), 0);
      expect(await store.read('7'), isNull);
      expect(await store.readTx('7'), isNull);
      expect(await pending.readSecrets(a), isNull);
    });

    test('one with no matching receipt keeps its recovery path', () async {
      final a = await keep(ballot(phase: PendingPhase.txProven, hash: '0xaa00bb11cc22'), withTx: true);
      await settledInMemory('0xsomethingelse');
      expect(await polls.resumeConfirmations(e3Id), 0);
      expect((await store.read('7'))?.id, a.id);
      expect(await pending.readSecrets(a), {'option': 1});
    });
  });
}
