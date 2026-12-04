import 'package:app/src/aztec/aztec_store.dart';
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
}
