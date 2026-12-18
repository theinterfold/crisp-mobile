import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:app/src/aztec/aztec_config.dart';
import 'package:app/src/aztec/aztec_polls.dart';
import 'package:app/src/aztec/aztec_store.dart';
import 'package:app/src/aztec/engine.dart';
import 'package:app/src/aztec/poll_models.dart';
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

/// The keystore without the platform: this phone holds the slot key of every poll.
class _FakeSecrets extends AztecSecrets {
  @override
  Future<SlotKey?> slotKey(BigInt e3Id) async => SlotKey(Uint8List(32), '0xslot');
}

const _pollJson = <String, dynamic>{
  'boardId': '2',
  'e3Id': '7',
  'creator': '0x8837e47c4Bb520ADE83AAB761C3B60679443af1B',
  'metadata': {
    'title': 'Test poll',
    'description': 'A test poll.',
    'organisation': 'Interfold',
    'options': ['Yes', 'No'],
  },
  'program': '0x3eCFB1F15FB66C524E6c93Da427bD42066FBE9c8',
  'paramSet': 4,
  'stage': 'KeyPublished',
  'opensAt': 1796235628,
  'closesAt': 1796314828,
  'committeeKeyCommitment': '0x22f6b992594041c00e3a5a0e2cac9e9ec3aa05e331fab1e72f0ca989b0518eb6',
  'numOptions': 2,
  'credits': '1',
  'rules': {'minAge': 18, 'allowMockDocuments': false, 'nationalityMode': 0, 'countries': <String>[], 'nationalityCommitment': '0'},
  'rootSubmitted': false,
};

/// Polls whose engine connection is a flag, not the SRS and the wallet.
class _ConnectingPolls extends AztecPolls {
  _ConnectingPolls({required super.config, required super.engine, required super.pending, required super.memory, required super.secrets});

  bool connected = false;

  @override
  Future<String> connect({void Function(StartStep)? onStep}) async {
    connected = true;
    return '0xaccount';
  }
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

/// The slot's log with one entry at tree index [index] (a newer input than the ballot saw).
Map<String, dynamic> _entriesAt(int index) => {
      'entries': [
        {'index': index, 'parentIndexPlusOne': 0, 'encryptedVoteHash': '0xdead', 'ctCommitment': '0x01'},
      ],
    };

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  final e3Id = BigInt.from(7);
  late Directory dir;
  late _FakeEngine engine;
  late _MemorySecrets secrets;
  late PendingActionStore store;
  late PendingActions pending;
  late PollMemoryStore memory;
  late _ConnectingPolls polls;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('checkpoint_binding_test');
    engine = _FakeEngine();
    secrets = _MemorySecrets();
    store = PendingActionStore(directory: () async => dir);
    pending = PendingActions(store: store, secrets: secrets);
    memory = PollMemoryStore(directory: () async => dir);
    polls = _ConnectingPolls(config: const AztecPollConfig(), engine: engine, pending: pending, memory: memory, secrets: _FakeSecrets());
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

  group('a ballot that was sent before the app was stopped is followed to its receipt as a session', () {
    const hash = '0xaa00bb11cc22';
    final poll = Poll.fromJson(_pollJson);

    const proof = {'vk': ['0x1'], 'proof': ['0x2'], 'public_inputs': ['0x3']};

    Future<PendingAction> sentVote() async {
      final a = ballot(phase: PendingPhase.sent, hash: hash)
        ..parentIndexPlusOne = 0
        ..lastSeenPlusOne = 0
        ..attestation = {'encryptedVoteHash': '0xabc'};
      await pending.save('7', {'option': 1, 'proofs': {'encryption': proof, 'ballot': proof}}, a);
      await memory.update(e3Id, (m) => m.recordVote(hash, 1, 1));
      return a;
    }

    test('following a receipt completes (the follower does not wait for itself)', () async {
      await sentVote();
      engine.handler = (cmd, args) => {'state': 'included', 'blockNumber': 12};
      final result = await polls.confirmBallot(e3Id, hash).timeout(const Duration(seconds: 5));
      expect((result.outcome, result.blockNumber), (VoteOutcome.included, 12));
    });

    test('resumeConfirmations leaves it to its session: nothing removes its action before the session reads it', () async {
      final a = await sentVote();
      expect(await polls.resumeConfirmations(e3Id), 0);
      expect((await store.read('7'))?.id, a.id);
      expect((await pending.readSecrets(a))?['option'], 1);
      final session = await polls.resumeCast(poll);
      expect(session, isNotNull);
      expect(session!.isMask, isFalse);
      expect(session.option, 1);
      session.dispose();
    });

    test('a failed receipt with the slot head moved makes the ballot again with the saved option', () async {
      await sentVote();
      final remade = Completer<void>();
      engine.handler = (cmd, args) {
        switch (cmd) {
          case 'confirm':
            return {'state': 'failed', 'error': 'The transaction reverted'};
          case 'slotEntries':
            return _entriesAt(3);
          default:
            // The ballot is made again: it starts by reading the round.
            if (!remade.isCompleted) remade.complete();
            throw StateError('stop here: $cmd');
        }
      };
      final session = (await polls.resumeCast(poll))!;
      // The made-again ballot stops at the fake engine's error, which the session shows: nothing else is left running.
      final stopped = Completer<void>();
      session.addListener(() {
        if (session.error != null && !stopped.isCompleted) stopped.complete();
      });
      unawaited(session.run());
      await remade.future.timeout(const Duration(seconds: 10));
      await stopped.future.timeout(const Duration(seconds: 10));
      expect(engine.calls, containsAllInOrder(['confirm', 'slotEntries', 'roundLogs']));
      expect(session.error, isNot(contains('not counted')));
      session.dispose();
    });

    test('the lost-race check connects the engine first: a cold reopen has not', () async {
      await sentVote();
      final cold = polls;
      final remade = Completer<void>();
      engine.handler = (cmd, args) {
        switch (cmd) {
          case 'confirm':
            return {'state': 'failed', 'error': 'The transaction reverted'};
          case 'slotEntries':
            if (!cold.connected) throw StateError('the wallet is not connected');
            return _entriesAt(3);
          default:
            if (!remade.isCompleted) remade.complete();
            throw StateError('stop here: $cmd');
        }
      };
      final session = (await cold.resumeCast(poll))!;
      final stopped = Completer<void>();
      session.addListener(() {
        if (session.error != null && !stopped.isCompleted) stopped.complete();
      });
      unawaited(session.run());
      await remade.future.timeout(const Duration(seconds: 10));
      await stopped.future.timeout(const Duration(seconds: 10));
      expect(engine.calls, contains('roundLogs'), reason: 'the head was read, so the lost race was seen');
      session.dispose();
    });

    test('a failed receipt with the slot head where it was is shown as not counted', () async {
      await sentVote();
      engine.handler = (cmd, args) => switch (cmd) {
            'confirm' => {'state': 'failed', 'error': 'The transaction reverted'},
            'slotEntries' => {'entries': <Map<String, dynamic>>[]},
            _ => throw StateError('unexpected $cmd'),
          };
      final session = (await polls.resumeCast(poll))!;
      final failed = Completer<void>();
      session.addListener(() {
        if (session.confirmation == CastConfirmation.failed && !failed.isCompleted) failed.complete();
      });
      unawaited(session.run());
      await failed.future.timeout(const Duration(seconds: 5));
      expect(session.error, contains('Your vote was not counted'));
      expect(engine.calls, isNot(contains('roundLogs')));
      session.dispose();
    });
  });
}
