import 'dart:io';

import 'package:app/src/crisp_chain.dart';
import 'package:app/src/rust/api/crisp.dart' show Census;
import 'package:app/src/ui/errors.dart';
import 'package:app/src/ui/format.dart';
import 'package:app/src/ui/round_status.dart';
import 'package:app/src/vote_flow.dart';
import 'package:flutter_test/flutter_test.dart';

RoundView _round(String stage, {int start = 100, int? deadline = 200}) => RoundView(
      e3Id: BigInt.one,
      server: null,
      e3: E3Record(
        inputWindowStart: start,
        inputWindowEnd: 200,
        requestTime: 0,
        program: '0x',
        paramSet: 4,
        committeeKeyCommitment: '0x1',
        requester: '0x',
      ),
      stage: stage,
      now: 0,
      commitmentDeadline: deadline,
      census: Census.merkle,
      eligible: true,
      balance: '1',
    );

void main() {
  test('every step of castVote maps to a step the voter sees, in order', () {
    var previous = 0;
    for (var step = 0; step <= VoteFlow.totalSteps; step++) {
      final index = proveStepOf(step);
      expect(index, greaterThanOrEqualTo(previous));
      expect(index, lessThan(confirmStep));
      previous = index;
    }
    expect(proveStepOf(VoteFlow.totalSteps), confirmStep - 1);
  });

  test('round phases follow the stage and the input window', () {
    expect(roundPhase(_round('Requested'), 150), RoundPhase.waitingForKey);
    expect(roundPhase(_round('KeyPublished'), 50), RoundPhase.notOpen);
    expect(roundPhase(_round('KeyPublished'), 150), RoundPhase.open);
    expect(roundPhase(_round('KeyPublished'), 250), RoundPhase.closed);
    expect(roundPhase(_round('KeyPublished', deadline: null), 150), RoundPhase.closed);
    expect(roundPhase(_round('CiphertextReady'), 150), RoundPhase.closed);
    expect(roundPhase(_round('Complete'), 150), RoundPhase.tallied);
    expect(roundPhase(_round('Failed'), 150), RoundPhase.failed);
  });

  test('errors are put in words for the voter', () {
    expect(describeError(VoteBlocked('This voter is not in the census of the round.')).title, 'You are not in this census');
    expect(describeError(VoteBlocked('The round is not accepting ballots (stage Requested).')).title, 'Voting is not open yet');
    expect(describeError(VoteBlocked('The census from the server does not match the root on Sepolia. Not voting.')).title, 'A safety check failed');
    expect(describeError(const SocketException('no route')).title, 'Cannot reach the network');
    expect(describeError(StateError('x')).title, 'Something went wrong');
  });

  test('formatting', () {
    expect(formatDuration(const Duration(seconds: 30)), 'under a minute');
    expect(formatDuration(const Duration(minutes: 12)), '12 min');
    expect(formatDuration(const Duration(hours: 2, minutes: 14)), '2 h 14 min');
    expect(formatClock(const Duration(seconds: 65)), '1:05');
    expect(shortAddress('0xa59d1b8e66d3e4459bea570bc49eb5c90772dbd5'), '0xa59d…dbd5');
    expect(optionLabel(0, 2), 'Yes');
    expect(optionLabel(1, 2), 'No');
    expect(optionLabel(2, 3), 'Option 3');
  });
}
