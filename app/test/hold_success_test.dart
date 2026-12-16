import 'package:app/src/aztec/aztec_polls.dart';
import 'package:app/src/aztec/aztec_store.dart';
import 'package:app/src/aztec/background_work.dart';
import 'package:flutter_test/flutter_test.dart';

/// A [BackgroundService] that records what the hold asks of the platform, without a platform channel.
class _RecordingService extends BackgroundService {
  final calls = <String>[];

  @override
  Future<void> begin({required String title, required String text, required int percent}) async => calls.add('begin');

  @override
  Future<void> update({required String title, required String text, required int percent}) async {}

  @override
  Future<void> end({required bool success, String? text}) async => calls.add(success ? 'end ok' : 'end failed');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('only a failed ballot ends the system task as failed', () {
    expect(castHoldSucceeded(VoteOutcome.included), isTrue);
    expect(castHoldSucceeded(VoteOutcome.pending), isTrue);
    expect(castHoldSucceeded(VoteOutcome.failed), isFalse);
  });

  test('only a failed registration ends the system task as failed', () {
    expect(registrationHoldSucceeded(RegistrationStep.done), isTrue);
    expect(registrationHoldSucceeded(RegistrationStep.failed), isFalse);
  });

  test('a hold released when the ballot is sent ends as done once, and a lost-race attempt takes it again', () async {
    final service = _RecordingService();
    final hold = ActionHold(title: 'Casting your vote', stepCount: 4, service: service);
    await hold.acquire('Checking');
    await hold.release(); // the ballot is sent and saved
    // What the receipt says afterwards does not touch the task.
    await hold.release(success: false);
    expect(service.calls, ['begin', 'end ok']);
    // The ballot lost the race for its slot: its next attempt holds again, and ends when that one is sent.
    await hold.acquire('Making your ballot again');
    expect(hold.held, isTrue);
    await hold.release();
    expect(service.calls, ['begin', 'end ok', 'begin', 'end ok']);
  });
}
