import 'package:app/src/aztec/passport_event_gate.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _event(String name, String requestId) => {'event': name, 'requestId': requestId};

void main() {
  test('events before the request id is known are held, then only the session\'s own are replayed', () {
    final gate = PassportEventGate();
    // An older proof of a request this session replaced arrives first, then this session's own events.
    expect(gate.accept(_event('proof', 'old')), isEmpty);
    expect(gate.accept(_event('bridgeConnected', 'mine')), isEmpty);
    expect(gate.accept(_event('requestReceived', 'mine')), isEmpty);
    final replayed = gate.bind('mine');
    expect(replayed.map((e) => e['event']), ['bridgeConnected', 'requestReceived']);
  });

  test('after the id is known only the session\'s own events pass', () {
    final gate = PassportEventGate()..bind('mine');
    expect(gate.accept(_event('proof', 'old')), isEmpty);
    expect(gate.accept(_event('proof', 'mine')), hasLength(1));
    // An event with no request id is nobody's.
    expect(gate.accept({'event': 'proof'}), isEmpty);
  });

  test('a flood before the id is known is bounded', () {
    final gate = PassportEventGate(maxBuffered: 3);
    for (var i = 0; i < 10; i++) {
      gate.accept(_event('generatingProof', 'mine'));
    }
    expect(gate.bind('mine'), hasLength(3));
  });

  test('a reset gate starts clean: no request id and no held events of the earlier run', () {
    final gate = PassportEventGate();
    gate.accept(_event('proof', 'earlier'));
    gate.bind('earlier');
    expect(gate.accept(_event('proof', 'earlier')), hasLength(1));

    gate.reset();
    expect(gate.requestId, isNull);
    // The earlier request's late event is held again (the id is unknown), and is dropped when the new request's id is bound.
    expect(gate.accept(_event('proof', 'earlier')), isEmpty);
    expect(gate.bind('later'), isEmpty);
    expect(gate.accept(_event('proof', 'earlier')), isEmpty);
    expect(gate.accept(_event('proof', 'later')), hasLength(1));
  });
}
