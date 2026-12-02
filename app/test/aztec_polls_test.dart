import 'dart:typed_data';

import 'package:app/src/aztec/poll_models.dart';
import 'package:app/src/config.dart';
import 'package:app/src/crisp_chain.dart';
import 'package:app/src/eth_rpc.dart';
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

  test('the publishInput transaction is the newest InputCommitted log of the slot', () async {
    final rpc = _LogsRpc();
    final chain = CrispChain(const CrispConfig(), rpc);
    final hash = await chain.publishInputTx(BigInt.from(7), '0xa05f5ba9c3d6fd2e17d2a1bd3f4d1bd29ea7afff', '0xfinalize');
    expect(hash, '0xpublish2');
    // The query names the program, the event, the round and the slot, over the blocks before the finalizeInput block.
    final filter = rpc.filters.single;
    expect(filter['address'], const CrispConfig().program);
    expect(filter['toBlock'], '0x1388');
    expect((filter['topics'] as List)[1], '0x${'00' * 31}07');
    expect((filter['topics'] as List)[3], '0x${'00' * 12}a05f5ba9c3d6fd2e17d2a1bd3f4d1bd29ea7afff');
  });
}

/// Answers `eth_getLogs` with two matches and the receipt of a transaction mined in block 5000.
class _LogsRpc extends EthRpc {
  _LogsRpc() : super('http://unused.invalid');
  final filters = <Map<String, dynamic>>[];

  @override
  Future<Map<String, dynamic>?> receipt(String txHash) async => {'blockNumber': '0x1388'};

  @override
  Future<dynamic> request(String method, List<Object?> params) async {
    expect(method, 'eth_getLogs');
    filters.add(params.single! as Map<String, dynamic>);
    return [
      {'transactionHash': '0xpublish1'},
      {'transactionHash': '0xpublish2'},
    ];
  }

  @override
  Future<Uint8List> call(String to, Uint8List data) => throw UnimplementedError();
}
