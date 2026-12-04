import 'dart:io';

import 'package:app/src/aztec/aztec_polls.dart' show PollBlocked;
import 'package:app/src/ui/errors.dart';
import 'package:app/src/ui/format.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('errors are put in words for the voter', () {
    expect(describeError(PollBlocked('The round is not open on Aztec yet.')).title, 'Cannot continue');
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
