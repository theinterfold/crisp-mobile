import 'dart:async';

import 'package:app/src/aztec/aztec_config.dart';
import 'package:app/src/aztec/aztec_polls.dart';
import 'package:app/src/aztec/engine.dart';
import 'package:app/src/aztec/pending_action.dart';
import 'package:flutter_test/flutter_test.dart';

PendingAction _action(String key) => PendingAction(kind: PendingKind.vote, key: key);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AztecPolls polls;
  setUp(() => polls = AztecPolls(config: const AztecPollConfig(), engine: AztecEngine(const AztecPollConfig())));

  test('a second transaction waits for the first, says so, and runs after it, whatever the first ends with', () async {
    final events = <String>[];
    final first = Completer<void>();
    final a = polls.withTxCheckpoints(_action('1'), (_) async {
      events.add('a starts');
      await first.future;
      events.add('a ends');
      throw StateError('a failed');
    }, what: 'your registration');
    // Let the first take the lock.
    await Future<void>.delayed(Duration.zero);
    final waited = <String>[];
    final b = polls.withTxCheckpoints(_action('2'), (_) async {
      events.add('b starts');
      return 'b';
    }, what: 'your ballot', onWait: waited.add);
    await Future<void>.delayed(const Duration(milliseconds: 10));
    expect(events, ['a starts']);
    expect(waited, ['your registration']);
    first.complete();
    await expectLater(a, throwsStateError);
    expect(await b, 'b');
    expect(events, ['a starts', 'a ends', 'b starts']);
    // The lock is free again: the next one does not wait.
    final again = <String>[];
    await polls.withTxCheckpoints(_action('3'), (_) async => 'c', onWait: again.add);
    expect(again, isEmpty);
    expect(polls.engine.onTxProven, isNull);
  });

  test('a second ballot of the same poll waits for the first; another poll does not', () async {
    final first = Completer<void>();
    final order = <String>[];
    final a = polls.afterEarlierBallot('9', () async {
      order.add('a');
      await first.future;
      order.add('a done');
    });
    await Future<void>.delayed(Duration.zero);
    final waited = <String>[];
    final b = polls.afterEarlierBallot('9', () async => order.add('b'), onWait: () => waited.add('9'));
    await polls.afterEarlierBallot('10', () async => order.add('other poll'), onWait: () => waited.add('10'));
    expect(waited, ['9']);
    expect(order, ['a', 'other poll']);
    first.complete();
    await a;
    await b;
    expect(order, ['a', 'other poll', 'a done', 'b']);
    // A failed ballot does not block the next one.
    await expectLater(polls.afterEarlierBallot('9', () async => throw StateError('x')), throwsStateError);
    expect(await polls.afterEarlierBallot('9', () async => 'ok'), 'ok');
  });
}
