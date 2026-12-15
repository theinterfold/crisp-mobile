import 'package:app/src/aztec/aztec_store.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a failed ballot is never the current vote again, whatever the order of the receipts', () {
    final memory = PollMemory()
      ..recordVote('0xa', 1, 0)
      ..recordVote('0xb', 2, 1);
    expect(memory.voteTx, '0xb');
    expect(memory.pendingVotes.map((v) => v.tx), ['0xa', '0xb']);

    // The second fails while the first is still pending: the first is the current vote.
    memory.settleVote('0xb', VoteOutcome.failed);
    expect((memory.voteTx, memory.option), ('0xa', 0));
    // Then the first fails too: no vote, and the failed second is not brought back.
    memory.settleVote('0xa', VoteOutcome.failed);
    expect((memory.voteTx, memory.votedAt, memory.option), (null, null, null));
  });

  test('the first ballot failing after the second is included keeps the second', () {
    final memory = PollMemory()
      ..recordVote('0xa', 1, 0)
      ..recordVote('0xb', 2, 1)
      ..settleVote('0xb', VoteOutcome.included)
      ..settleVote('0xa', VoteOutcome.failed);
    expect((memory.voteTx, memory.option), ('0xb', 1));
    expect(memory.pendingVotes, isEmpty);
  });

  test('a vote from before the records is the predecessor of the next one', () {
    final memory = PollMemory(voteTx: '0xold', votedAt: 5, option: 1)..recordVote('0xnew', 9, 0);
    memory.settleVote('0xnew', VoteOutcome.failed);
    expect((memory.voteTx, memory.votedAt, memory.option), ('0xold', 5, 1));
  });

  test('the records survive the file', () {
    final memory = PollMemory()
      ..recordVote('0xa', 1, 0)
      ..settleVote('0xa', VoteOutcome.included);
    final again = PollMemory.fromJson(memory.toJson());
    expect((again.voteTx, again.votes.single.outcome), ('0xa', VoteOutcome.included));
  });

  test('a mask never changes the current vote, whatever its outcome', () {
    final memory = PollMemory()
      ..recordVote('0xa', 1, 1)
      ..recordMask('0xm1', 2, '0xslot1')
      ..recordMask('0xm2', 3, '0xslot2');
    expect((memory.voteTx, memory.option, memory.votedAt), ('0xa', 1, 1));
    expect(memory.pendingBallots, ['0xa', '0xm1', '0xm2']);
    expect(memory.lastMask?.tx, '0xm2');

    memory.settleMask('0xm2', VoteOutcome.failed);
    expect((memory.voteTx, memory.option), ('0xa', 1));
    expect(memory.lastMask?.tx, '0xm1');
    expect(memory.votes.single.outcome, VoteOutcome.pending);
    expect(memory.pendingBallots, ['0xa', '0xm1']);
  });

  test('a failed mask rolls back only its own record; an unsettled one stays', () {
    final memory = PollMemory()
      ..recordMask('0xm1', 1, '0xs')
      ..recordMask('0xm2', 2, '0xs')
      ..settleMask('0xm1', VoteOutcome.included)
      ..settleMask('0xm2', VoteOutcome.failed);
    expect(memory.masks.map((m) => m.outcome), [VoteOutcome.included, VoteOutcome.failed]);
    expect(memory.lastMask?.tx, '0xm1');
    // A transaction that is not a mask changes nothing.
    memory.settleMask('0xother', VoteOutcome.failed);
    expect(memory.masks.map((m) => m.outcome), [VoteOutcome.included, VoteOutcome.failed]);
    expect(memory.hasMask('0xm1'), isTrue);
    expect(memory.hasMask('0xother'), isFalse);
    // With no receipt for it, a mask is neither dropped nor settled.
    memory.recordMask('0xm3', 3, '0xs');
    expect(memory.pendingMasks.map((m) => m.tx), ['0xm3']);
    expect(memory.lastMask?.tx, '0xm3');
  });

  test('masks survive the file, and a file from before masks reads as none', () {
    final memory = PollMemory()
      ..recordMask('0xm', 7, '0xslot')
      ..settleMask('0xm', VoteOutcome.included);
    final again = PollMemory.fromJson(memory.toJson());
    expect((again.masks.single.tx, again.masks.single.slot, again.masks.single.outcome), ('0xm', '0xslot', VoteOutcome.included));
    expect(PollMemory.fromJson({'staging_used': 2}).masks, isEmpty);
  });

  group('staging counters survive a restore of either place that keeps them', () {
    test('the larger of the poll file and the keystore counts', () {
      expect(combineStagingUsed(0, 3), 3);
      expect(combineStagingUsed(5, 3), 5);
      expect(combineStagingUsed(0, 0), 0);
      expect(parseStagingUsed(null), 0);
      expect(parseStagingUsed('garbage'), 0);
      expect(parseStagingUsed('-2'), 0);
      expect(parseStagingUsed('4'), 4);
    });

    test('the keystore keeps the counter next to the slot key, never lowers it, and each network has its own', () async {
      FlutterSecureStorage.setMockInitialValues({});
      final testnet = AztecSecrets();
      final mainnet = AztecSecrets(namespace: 'mainnet');
      final poll = BigInt.from(7);
      expect(await testnet.stagingUsed(poll), 0);
      await testnet.raiseStagingUsed(poll, 3);
      await testnet.raiseStagingUsed(poll, 2);
      expect(await testnet.stagingUsed(poll), 3);
      expect(await mainnet.stagingUsed(poll), 0);
      expect(await testnet.stagingUsed(BigInt.from(8)), 0);
    });

    test('a phone restored from a backup that has the slot key but lost the poll file keeps its counter', () async {
      // The poll file as it was before the restore; the keystore entry was restored with the slot key.
      final file = PollMemory(stagingUsed: 4);
      final restoredFile = PollMemory.fromJson(file.toJson());
      expect(restoredFile.stagingUsed, 4);
      FlutterSecureStorage.setMockInitialValues({'staging_used_v1_7': '4'});
      final fresh = PollMemory();
      expect(combineStagingUsed(fresh.stagingUsed, await AztecSecrets().stagingUsed(BigInt.from(7))), 4);
    });
  });
}
