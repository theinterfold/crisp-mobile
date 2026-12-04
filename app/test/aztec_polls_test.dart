import 'dart:math';

import 'package:app/src/aztec/aztec_polls.dart';
import 'package:app/src/aztec/poll_models.dart';
import 'package:flutter_test/flutter_test.dart';

/// `l1.round` of the engine for the test poll (board poll 2), as the live deployment answered it.
const _pollJson = <String, dynamic>{
  'boardId': '2',
  'e3Id': '38930326319305342630498894574530831019585153972814617856064346383125355429895',
  'creator': '0x8837e47c4Bb520ADE83AAB761C3B60679443af1B',
  'metadata': {
    'title': 'CRISP mobile test poll',
    'description': 'A test poll for the CRISP mobile app.',
    'organisation': 'Interfold',
    'options': ['Yes', 'No'],
  },
  'program': '0x3eCFB1F15FB66C524E6c93Da427bD42066FBE9c8',
  'paramSet': 4,
  'stage': 'KeyPublished',
  'opensAt': 1796235628,
  'closesAt': 1796314828,
  'committeeKeyCommitment': '0x22f6b992594041c00e3a5a0e2cac9e9ec3aa05e331fab1e72f0ca989b0518eb6',
  'numOptions': 2,
  'credits': '1',
  'rules': {'minAge': 18, 'allowMockDocuments': false, 'nationalityMode': 0, 'countries': <String>[], 'nationalityCommitment': '0'},
  'rootSubmitted': false,
};

AztecRoundStatus _status({required bool keyPublished, List<String> members = const []}) => AztecRoundStatus.fromJson({
      'opened': true,
      'keyPublished': keyPublished,
      'closed': false,
      'members': members,
      'inputs': 0,
      'census': {'root': '0', 'leaves': <String>[]},
      'txs': {'members': <String>[], 'inputs': <String>[]},
    });

void main() {
  final poll = Poll.fromJson(_pollJson);

  test('a poll reads as the engine reports it', () {
    expect(poll.title, 'CRISP mobile test poll');
    expect(poll.optionLabel(1), 'No');
    expect(poll.rules.ageText, '18 or older');
    expect(poll.rules.nationalityText, 'Any nationality');
    expect(poll.rules.documentsText, 'Real documents only');
  });

  test('a round that is not on the board has no title but keeps its rules', () {
    final round = Poll.fromJson({..._pollJson, 'boardId': null, 'metadata': null});
    expect(round.title, 'Round 38930…9895');
    expect(round.optionLabel(0), 'Option 1');
    expect(round.rules.minAge, 18);
  });

  test('the phase waits for the key on Aztec as well as on Ethereum', () {
    final during = poll.opensAt + 60;
    expect(poll.phase(poll.opensAt - 1, _status(keyPublished: true)), PollPhase.scheduled);
    expect(poll.phase(during, _status(keyPublished: false)), PollPhase.preparing);
    expect(poll.phase(during, _status(keyPublished: true)), PollPhase.open);
    expect(poll.phase(during, null), PollPhase.open);
    expect(poll.phase(poll.closesAt, _status(keyPublished: true)), PollPhase.tallying);
  });

  test('a key that never came stalls the poll when its window is over', () {
    final early = Poll.fromJson({..._pollJson, 'stage': 'Requested'});
    expect(early.phase(early.closesAt - 1, null), PollPhase.preparing);
    expect(early.phase(early.closesAt, null), PollPhase.stalled);
  });

  test('registration is matched by slot address, whatever the case', () {
    final status = _status(keyPublished: true, members: ['0xF9e77cd6796E92B2c98Cf6350281611cBE02670B']);
    expect(status.isRegistered('0xf9e77cd6796e92b2c98cf6350281611cbe02670b'), isTrue);
    expect(status.isRegistered('0x0000000000000000000000000000000000000001'), isFalse);
  });

  group('mask target', () {
    const own = '0x00000000000000000000000000000000000000a1';
    const members = [own, '0x00000000000000000000000000000000000000b2', '0x00000000000000000000000000000000000000c3'];

    test('"my own ballot" masks this phone\'s slot and needs one', () {
      expect(maskSlot(MaskTarget.self, ownSlot: own, members: members), own);
      expect(() => maskSlot(MaskTarget.self, ownSlot: null, members: members), throwsA(isA<PollBlocked>()));
    });

    test('"a random voter" picks a registered slot, each with the same chance', () {
      final random = Random(7);
      final counts = <String, int>{};
      for (var i = 0; i < 3000; i++) {
        final slot = maskSlot(MaskTarget.random, ownSlot: own, members: members, random: random);
        counts[slot] = (counts[slot] ?? 0) + 1;
      }
      expect(counts.keys.toSet(), members.toSet());
      for (final count in counts.values) {
        expect(count, inInclusiveRange(850, 1150));
      }
    });

    test('with nobody registered there is no one to mask', () {
      expect(() => maskSlot(MaskTarget.random, ownSlot: null, members: const []), throwsA(isA<PollBlocked>()));
    });
  });

  test('a mask lists its own steps, a vote its own', () {
    expect(castStepLabel(CastStep.encrypt, mask: true), 'Encrypt an empty ballot');
    expect(castStepLabel(CastStep.encrypt, mask: false), 'Encrypt the ballot');
    expect(castStepLabel(CastStep.pass, mask: true), castStepLabel(CastStep.pass, mask: false));
  });
}
