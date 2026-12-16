import 'package:app/src/aztec/aztec_polls.dart';
import 'package:app/src/aztec/aztec_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('only a failed ballot ends the system task as failed', () {
    expect(castHoldSucceeded(VoteOutcome.included), isTrue);
    expect(castHoldSucceeded(VoteOutcome.pending), isTrue);
    expect(castHoldSucceeded(VoteOutcome.failed), isFalse);
  });

  test('only a failed registration ends the system task as failed', () {
    expect(registrationHoldSucceeded(RegistrationStep.done), isTrue);
    expect(registrationHoldSucceeded(RegistrationStep.failed), isFalse);
  });
}
