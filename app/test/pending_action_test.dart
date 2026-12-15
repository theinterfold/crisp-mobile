import 'dart:convert';
import 'dart:io';

import 'package:app/src/aztec/aztec_store.dart';
import 'package:app/src/aztec/background_work.dart';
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

/// A store whose record writes stop (the app stopped) while [stop] is set.
class _StopsBeforePublishing extends PendingActionStore {
  _StopsBeforePublishing(Directory directory) : super(directory: () async => directory);

  bool stop = false;

  @override
  Future<void> write(PendingAction action) {
    if (stop) throw StateError('the app stopped');
    return super.write(action);
  }
}

PendingAction _again(PendingAction action) => PendingAction.fromJson(jsonDecode(jsonEncode(action.toJson())) as Map<String, dynamic>);

const _now = 1000000;

Map<String, dynamic> _attestation(int expiresAt) => {
      'inputId': '0xaa',
      'encryptedVoteHash': '0xbb',
      'expiresAt': '$expiresAt',
      'signature': '0xcc',
      'signer': '0xdd',
    };

void main() {
  group('where a stopped cast continues', () {
    test('every saved step names the next one, through a restart at each', () {
      var action = PendingAction(kind: PendingKind.vote, key: '7', phase: PendingPhase.proved, slot: '0xslot', ciphertext: '0x01', ctCommitment: '0x02', parentIndexPlusOne: 0);
      expect(action.castResume(_now), CastResume.stage);

      action = _again(action..beginStaging(3));
      expect(action.stagingCounter, 3);
      expect(action.castResume(_now), CastResume.restage);

      action = _again(action..stagedWith(_attestation(_now + 3600)));
      expect(action.castResume(_now), CastResume.cast);

      action = _again(action..txProvenWith('0xtx', _now + 600));
      expect((action.txHash, action.txExpiresAt), ('0xtx', _now + 600));
      expect(action.castResume(_now), CastResume.sendProven);

      action = _again(action..sentTx('0xtx'));
      expect(action.castResume(_now), CastResume.confirm);
    });

    test('a record that only started has nothing to continue from', () {
      expect(PendingAction(kind: PendingKind.vote, key: '7').castResume(_now), CastResume.fresh);
    });

    test('a saved attestation that is still valid is reused: no staging request, the counter stays', () {
      final action = PendingAction(kind: PendingKind.vote, key: '7', phase: PendingPhase.proved)
        ..beginStaging(4)
        ..stagedWith(_attestation(_now + 3600));
      expect(action.castResume(_now), CastResume.cast);
      expect(_again(action).stagingCounter, 4);
      expect(_again(action).spentPasses, isEmpty);
    });

    test('an expired attestation means a spent pass: the next counter is taken and the spent one is recorded', () {
      final action = PendingAction(kind: PendingKind.mask, key: '7', phase: PendingPhase.proved)
        ..beginStaging(5)
        ..stagedWith(_attestation(_now + 30));
      expect(action.castResume(_now), CastResume.restage);
      // The phone counted 6 passes as used already: the next one is #6, never a counter it used.
      action.abandonPass(nextStagingCounter(action.stagingCounter!, 6));
      expect((action.stagingCounter, action.attestation, action.phase), (6, null, PendingPhase.staging));
      expect(action.spentPasses, [5]);
      expect(_again(action).spentPasses, [5]);
      expect(action.castResume(_now), CastResume.restage);
    });

    test('a counter saved without an attestation is tried once; the server saying it is spent advances the counter', () {
      final action = PendingAction(kind: PendingKind.vote, key: '7', phase: PendingPhase.proved)..beginStaging(2);
      // The stop came between the request and the saved answer: the same counter is tried, nothing is recorded as spent yet.
      final resumed = _again(action);
      expect(resumed.castResume(_now), CastResume.restage);
      expect(resumed.stagingCounter, 2);
      expect(resumed.spentPasses, isEmpty);

      // The server's answer to the repeated request, as the engine reports it.
      expect(isTagUsed('CRISP server input staging failed (400 Bad Request): {"error":"The staging pass was already used"}'), isTrue);
      expect(isTagUsed('CRISP server input staging failed (500): boom'), isFalse);
      resumed.abandonPass(nextStagingCounter(2, 3));
      expect(resumed.stagingCounter, 3);
      expect(resumed.spentPasses, [2]);

      // A pass spent twice over is recorded once.
      resumed.abandonPass(nextStagingCounter(3, 3));
      resumed.stagingCounter = 3;
      resumed.abandonPass(4);
      expect(resumed.spentPasses, [2, 3]);
    });

    test('a failed transaction lost the race for its slot when the contract says the parent is not the head', () {
      expect(isLostRace('The transaction reverted: APP_LOGIC_REVERTED. Assertion failed: parent is not the slot head', headMoved: false), isTrue);
      // A dropped transaction does not say why: only a head that moved makes it a lost race.
      expect(isLostRace('The node dropped the transaction.', headMoved: true), isTrue);
      expect(isLostRace('The node dropped the transaction.', headMoved: false), isFalse);
      // A revert the engine reports without a reason: a lost race only when the head moved.
      expect(isLostRace('The transaction reverted: APP_LOGIC_REVERTED.', headMoved: true), isTrue);
      expect(isLostRace('The transaction reverted: APP_LOGIC_REVERTED.', headMoved: false), isFalse);
      expect(isLostRace('Simulation failed: attestation expired', headMoved: true), isFalse);
      expect(isLostRace(null, headMoved: true), isFalse);
      expect(lostRaceAttempts, 3);
    });

    test('the next counter is never one the phone already used', () {
      expect(nextStagingCounter(2, 0), 3);
      expect(nextStagingCounter(2, 7), 7);
    });

    test('an attestation is used until its margin before the expiry', () {
      final fresh = PendingAction(kind: PendingKind.vote, key: '7')
        ..phase = PendingPhase.staged
        ..stagingCounter = 0
        ..attestation = _attestation(_now + attestationMargin.inSeconds + 5);
      expect(fresh.castResume(_now), CastResume.cast);
      expect(fresh.castResume(_now + 10), CastResume.restage);
      fresh.attestation = null;
      expect(fresh.castResume(_now), CastResume.restage);
    });

    test('a proven transaction that was sent again and failed to prove stays resumable from its attestation', () {
      final action = PendingAction(kind: PendingKind.vote, key: '7')
        ..beginStaging(1)
        ..stagedWith(_attestation(_now + 7200))
        ..txProvenWith('0xold', _now - 10);
      // The host learned the old transaction cannot be mined: it goes back to "staged" and proves a new one from the same attestation.
      action
        ..phase = PendingPhase.staged
        ..txHash = null
        ..txExpiresAt = null;
      expect(_again(action).castResume(_now), CastResume.cast);
    });
  });

  group('registration', () {
    test('a ZKPassport proof is usable until its validity runs out, with a margin', () {
      final action = PendingAction(kind: PendingKind.registration, key: '7', phase: PendingPhase.proved, proofRequestedAt: _now);
      expect(action.registrationProofUsable(_now + 60, 3600), isTrue);
      expect(action.registrationProofUsable(_now + 3600 - 60, 3600), isFalse);
      expect(action.registrationProofUsable(_now + 4000, 3600), isFalse);
      expect(PendingAction(kind: PendingKind.registration, key: '7').registrationProofUsable(_now, 3600), isFalse);
    });

    test('a proof that arrived late counts from its request, not from its delivery', () {
      // Requested 50 minutes ago, delivered a minute ago: the contract sees a proof dated after the request, at most 50 minutes old.
      final action = PendingAction(kind: PendingKind.registration, key: '7', phase: PendingPhase.proved, proofRequestedAt: _now - 3000);
      expect(action.registrationProofUsable(_now, 3600), isTrue);
      expect(action.registrationProofUsable(_now + 600, 3600), isFalse);
    });
  });

  group('what is kept where', () {
    late Directory dir;
    late PendingActionStore store;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('pending_action_test');
      store = PendingActionStore(directory: () async => dir);
    });

    tearDown(() => dir.deleteSync(recursive: true));

    test('records and the proven transaction survive a new store, and writes replace atomically', () async {
      final action = PendingAction(kind: PendingKind.vote, key: '7', phase: PendingPhase.staged, slot: '0xslot')..attestation = _attestation(_now);
      await store.write(action);
      await store.writeTx('7', base64.encode(List.filled(1000, 7)));
      await store.update('7', (a) => a.txProvenWith('0xtx', _now));

      final reopened = PendingActionStore(directory: () async => dir);
      final read = await reopened.read('7');
      expect((read?.phase, read?.txHash, read?.slot), (PendingPhase.txProven, '0xtx', '0xslot'));
      expect(base64.decode((await reopened.readTx('7'))!), List.filled(1000, 7));
      expect(dir.listSync().where((f) => f.path.endsWith('.tmp')), isEmpty);
    });

    test('updating a record that is not there does nothing', () async {
      expect(await store.update('nope', (a) => a.phase = PendingPhase.sent), isNull);
      expect(await store.all(), isEmpty);
    });

    test('a torn file reads as nothing saved', () async {
      File('${dir.path}/aztec-pending.json').writeAsStringSync('{"7": {"kind"');
      expect(await store.read('7'), isNull);
    });

    test('concurrent writes of different actions both land', () async {
      await Future.wait([
        store.write(PendingAction(kind: PendingKind.vote, key: '1')),
        store.write(PendingAction(kind: PendingKind.diagnostic, key: 'diagnostic')),
        store.write(PendingAction(kind: PendingKind.mask, key: '2')),
      ]);
      expect((await store.all()).map((a) => a.key).toSet(), {'1', '2', 'diagnostic'});
    });

    test('nothing secret reaches the plain file: not the option, not the proofs', () async {
      final secrets = _MemorySecrets();
      final proofs = BallotProofs(
        encryption: const ProofFields(vk: ['0xvk1'], proof: ['0xproof1'], publicInputs: ['0xpi1']),
        ballot: const ProofFields(vk: ['0xvk2'], proof: ['0xproof2'], publicInputs: ['0x0', '0x1', '0x2', '0x3', '0xroot']),
      );
      final pending = PendingActions(store: store, secrets: secrets);
      await secrets.write('7', CastSecrets(option: 3, proofs: proofs).toJson());
      await store.write(PendingAction(kind: PendingKind.vote, key: '7', phase: PendingPhase.proved, slot: '0xslot', ciphertext: '0xcipher'));

      final plain = File('${dir.path}/aztec-pending.json').readAsStringSync();
      expect(plain, isNot(contains('option')));
      expect(plain, isNot(contains('0xproof')));
      expect(plain, isNot(contains('0xvk')));
      expect(plain, contains('0xcipher'));

      final restored = CastSecrets.fromJson((await secrets.read('7'))!);
      expect((restored.option, restored.proofs.censusRoot), (3, '0xroot'));
      expect(restored.proofs.ballot.proof, ['0xproof2']);

      // Once the receipt settles the ballot, everything of it goes: the secrets, the record and the kept transaction.
      await store.writeTx('7', 'AAAA');
      await pending.forget('7');
      expect(await secrets.read('7'), isNull);
      expect(await store.read('7'), isNull);
      expect(await store.readTx('7'), isNull);
    });
  });

  group('cleanup that survives a stop', () {
    late Directory dir;
    late PendingActionStore store;
    late _MemorySecrets secrets;
    late PendingActions pending;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('pending_cleanup_test');
      store = PendingActionStore(directory: () async => dir);
      secrets = _MemorySecrets();
      pending = PendingActions(store: store, secrets: secrets);
    });

    tearDown(() => dir.deleteSync(recursive: true));

    test('a receipt settles its own action, never a later action of the same poll', () async {
      final first = PendingAction(kind: PendingKind.vote, key: '7', phase: PendingPhase.sent, ciphertext: '0xa', startedAt: 1)..txHash = '0xtx1';
      await store.write(first);
      // The poll's next action replaced the record before the follower of the first one cleaned up.
      final second = PendingAction(kind: PendingKind.vote, key: '7', phase: PendingPhase.proved, ciphertext: '0xb', startedAt: 2);
      await pending.save('7', {'option': 1}, second);
      expect(await pending.settle(first), isFalse);
      expect((await store.read('7'))?.ciphertext, '0xb');
      expect(await pending.readSecrets(second), {'option': 1});
      expect(await pending.settle(_again(second)), isTrue);
      expect(await store.read('7'), isNull);
      expect(await secrets.read('7'), isNull);
    });

    test('a record that was settled is not written again by an action that still holds it', () async {
      final action = PendingAction(kind: PendingKind.vote, key: '7', phase: PendingPhase.txProven, ciphertext: '0xa', startedAt: 1)..txHash = '0xtx';
      await store.write(action);
      await pending.settle(_again(action));
      expect(await store.markSent(action, '0xtx'), isFalse);
      expect(await store.read('7'), isNull);
    });

    test('marking sent changes the record that is still the action\'s', () async {
      final action = PendingAction(kind: PendingKind.vote, key: '7', phase: PendingPhase.txProven, ciphertext: '0xa', startedAt: 1)..txHash = '0xtx';
      await store.write(action);
      expect(await store.markSent(action, '0xtx'), isTrue);
      expect((await store.read('7'))?.phase, PendingPhase.sent);
    });

    test('a transaction file whose record is gone is removed, and one with a record is kept', () async {
      await store.write(PendingAction(kind: PendingKind.vote, key: '7'));
      await store.writeTx('7', 'AAAA');
      File('${dir.path}/aztec-pending-tx-8.b64').writeAsStringSync('BBBB');
      File('${dir.path}/aztec-pending-tx-9.b64.tmp').writeAsStringSync('CCCC');
      await store.all();
      expect(await store.readTx('7'), 'AAAA');
      expect(File('${dir.path}/aztec-pending-tx-8.b64').existsSync(), isFalse);
      expect(File('${dir.path}/aztec-pending-tx-9.b64.tmp').existsSync(), isFalse);
    });

    test('secrets whose record is gone are removed; secrets of a saved action are not', () async {
      await secrets.write('7', {'option': 1});
      await pending.reconcile('7');
      expect(await secrets.read('7'), isNull);
      await pending.save('8', {'option': 2}, PendingAction(kind: PendingKind.vote, key: '8'));
      await pending.reconcile('8');
      expect(await secrets.read('8'), {'option': 2});
    });

    test('a record and its secrets stay paired while another action replaces it, whatever step the stop comes at', () async {
      final stopping = _StopsBeforePublishing(dir);
      final guarded = PendingActions(store: stopping, secrets: secrets);
      final registration = PendingAction(kind: PendingKind.registration, key: '7', phase: PendingPhase.proved);
      await guarded.save('7', {'proof': 'zk'}, registration);

      // A cast replaces it; the app stops after the new secrets are kept and before the new record is published.
      final ballot = PendingAction(kind: PendingKind.vote, key: '7', phase: PendingPhase.proved, ciphertext: '0xb');
      stopping.stop = true;
      await expectLater(guarded.save('7', {'option': 1}, ballot), throwsStateError);
      final survivor = (await store.read('7'))!;
      expect(survivor.kind, PendingKind.registration);
      expect(await guarded.readSecrets(survivor), {'proof': 'zk'}, reason: 'the old record still has its own secrets');
      expect(secrets.data.length, 2, reason: 'the new secrets wait, named by no record');
      await guarded.reconcile('7');
      expect(secrets.data.length, 1);
      expect(await guarded.readSecrets(survivor), {'proof': 'zk'});

      // The replacement is published: the record names the new secrets, and the old ones are gone.
      stopping.stop = false;
      await guarded.save('7', {'option': 1}, ballot);
      final replaced = (await store.read('7'))!;
      expect(replaced.kind, PendingKind.vote);
      expect(replaced.secretKey, isNot(registration.secretKey));
      expect(await guarded.readSecrets(replaced), {'option': 1});
      expect(secrets.data.length, 1);
    });

    test('a stop after the replacement is published leaves old secrets that no record names, and they are removed', () async {
      final registration = PendingAction(kind: PendingKind.registration, key: '7', phase: PendingPhase.proved);
      await pending.save('7', {'proof': 'zk'}, registration);
      final ballot = PendingAction(kind: PendingKind.vote, key: '7', phase: PendingPhase.proved);
      await pending.save('7', {'option': 1}, ballot);
      // The removal of the old secrets did not happen (the app stopped): put them back.
      await secrets.write(registration.secretKey, {'proof': 'zk'});
      await pending.reconcile('7');
      expect(secrets.data.keys.toList(), [ballot.secretKey]);
    });

    test('a record written before actions had an id and a secret key of their own keeps working', () async {
      File('${dir.path}/aztec-pending.json').writeAsStringSync(
        jsonEncode({
          '7': {'kind': 'vote', 'key': '7', 'phase': 'proved', 'started_at': 5, 'ciphertext': '0xa'},
        }),
      );
      await secrets.write('7', {'option': 2});
      final legacy = (await store.read('7'))!;
      expect(legacy.secretKey, '7');
      expect(await pending.readSecrets(legacy), {'option': 2});
      expect(legacy.isSame((await store.read('7'))!), isTrue, reason: 'it is named the same way every time it is read');
      await pending.reconcile('7');
      expect(await pending.readSecrets(legacy), {'option': 2});
      // A new action replaces it and takes the other name; the legacy secrets go after the new record is published.
      final next = PendingAction(kind: PendingKind.mask, key: '7');
      await pending.save('7', {'option': null}, next);
      expect(next.secretKey, isNot('7'));
      expect(secrets.data.keys.toList(), [next.secretKey]);
    });
  });

  group('what a resumed ballot records', () {
    test('a ballot is recorded once, whoever got to it first', () {
      final memory = PollMemory()..recordVote('0xa', 1, 0);
      expect(memory.hasBallot('0xa'), isTrue);
      expect(memory.hasBallot('0xb'), isFalse);
      memory.recordMask('0xm', 2, '0xslot');
      expect(memory.hasBallot('0xm'), isTrue);
    });
  });

  group('the progress the system shows', () {
    int percent(int step, int seconds) => actionProgressPercent(stepIndex: step, stepCount: 6, inStep: Duration(seconds: seconds));

    test('grows inside a step, never reaches the next one, and moves on with the step', () {
      expect(percent(0, 0), 0);
      var last = -1;
      for (final seconds in [0, 5, 20, 60, 180, 600, 3600]) {
        final now = percent(2, seconds);
        expect(now, greaterThanOrEqualTo(last));
        expect(now, lessThan(percent(3, 0)));
        last = now;
      }
      expect(percent(2, 60), greaterThan(percent(2, 0)));
      expect(percent(3, 0), greaterThan(percent(2, 3600)));
    });

    test('is never 100 while the action runs', () {
      expect(percent(5, 0), 99);
      expect(percent(4, 100000), lessThan(100));
    });
  });

  group('fee tickets', () {
    test('a ticket the chain says was spent is recognized, a spent staging pass is not one', () {
      expect(isTicketSpent('Invalid tx: Existing nullifier 0x12'), isTrue);
      expect(isTicketSpent('the staging pass was already used'), isFalse);
      expect(isTicketSpent('the node did not answer'), isFalse);
      expect(isTicketSpent('some other nullifier thing'), isFalse);
    });
  });
}
