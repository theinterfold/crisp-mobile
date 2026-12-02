import '../vote_flow.dart';

/// Where a round stands, in the words the voter's screen uses.
enum RoundPhase { waitingForKey, notOpen, open, closed, tallied, failed }

RoundPhase roundPhase(RoundView round, int now) =>
    roundPhaseOf(round.stage, start: round.e3.inputWindowStart, deadline: round.commitmentDeadline, now: now);

RoundPhase roundPhaseOf(String stage, {required int start, required int? deadline, required int now}) {
  switch (stage) {
    case 'Failed':
      return RoundPhase.failed;
    case 'Complete':
      return RoundPhase.tallied;
    case 'CiphertextReady':
      return RoundPhase.closed;
    case 'KeyPublished':
      if (now < start) return RoundPhase.notOpen;
      if (deadline == null || now >= deadline) return RoundPhase.closed;
      return RoundPhase.open;
    default:
      return RoundPhase.waitingForKey;
  }
}

/// The steps the voter sees while a ballot is made and sent.
const proveSteps = <String>[
  'Check round',
  'Encrypt',
  'Prove encryption',
  'Prove ballot',
  'Prove fold',
  'Send',
  'Confirmed on Sepolia',
];

/// Index of the confirmation step: it follows the proof, once the relay has the ballot.
const confirmStep = 6;

/// Which entry of [proveSteps] the step `n` of `VoteFlow.castVote` belongs to. The ten steps are
/// the key check, encrypt, sign, three proofs (witness then proof each) and the send.
int proveStepOf(int castStep) {
  const byStep = [0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5];
  return byStep[castStep.clamp(0, VoteFlow.totalSteps)];
}
