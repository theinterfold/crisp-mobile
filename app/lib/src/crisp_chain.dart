import 'dart:typed_data';

import 'config.dart';
import 'eth_rpc.dart';
import 'hex.dart';

/// The Interfold lifecycle stages, in contract order.
const e3Stages = ['None', 'Requested', 'CommitteeFinalized', 'KeyPublished', 'CiphertextReady', 'Complete', 'Failed'];

/// What the coordinator stores for a round (`Interfold.getE3`).
class E3Record {
  E3Record({
    required this.inputWindowStart,
    required this.inputWindowEnd,
    required this.requestTime,
    required this.program,
    required this.paramSet,
    required this.committeeKeyCommitment,
    required this.requester,
  });

  final int inputWindowStart;
  final int inputWindowEnd;
  final int requestTime;
  final String program;
  final int paramSet;

  /// All zero until the committee key is published.
  final String committeeKeyCommitment;
  final String requester;

  bool get keyPublished => !RegExp(r'^0x0*$').hasMatch(committeeKeyCommitment);
}

/// The BFV parameters a coordinator registers for a parameter set.
class RegisteredParams {
  RegisteredParams(this.degree, this.plaintextModulus, this.moduli);
  final BigInt degree;
  final BigInt plaintextModulus;
  final List<BigInt> moduli;
}

/// The part of `CRISPProgram.getRoundData` a client checks.
class RoundData {
  RoundData(this.merkleRoot, this.numOptions, this.creditMode, this.numberOfVotes);
  final BigInt merkleRoot;
  final int numOptions;
  final int creditMode;
  final int numberOfVotes;
}

/// Reads of the Interfold coordinator and the CRISP program.
class CrispChain {
  CrispChain(this.config, this.rpc);

  final CrispConfig config;
  final EthRpc rpc;

  Future<E3Record> getE3(BigInt e3Id) async {
    final data = await rpc.call(config.interfold, Abi.calldata('0x406ed35c', [Abi.word(e3Id)]));
    // A dynamic struct: the first word is the offset of the struct, whose fields follow.
    final base = Abi.uintAt(data, 0).toInt() ~/ 32;
    BigInt field(int i) => Abi.uintAt(data, base + i);

    return E3Record(
      requestTime: field(2).toInt(),
      inputWindowStart: field(3).toInt(),
      inputWindowEnd: field(4).toInt(),
      program: Abi.addressAt(data, base + 6),
      paramSet: field(7).toInt(),
      committeeKeyCommitment: Abi.bytes32At(data, base + 11),
      requester: Abi.addressAt(data, base + 14),
    );
  }

  Future<String> stage(BigInt e3Id) async {
    final data = await rpc.call(config.interfold, Abi.calldata('0xcfbdc98d', [Abi.word(e3Id)]));
    final index = Abi.uintAt(data, 0).toInt();
    return index < e3Stages.length ? e3Stages[index] : 'Unknown($index)';
  }

  /// The BFV parameters the coordinator registered for `paramSet`.
  Future<RegisteredParams> registeredParams(int paramSet) async {
    final data = await rpc.call(config.interfold, Abi.calldata('0x5d168418', [Abi.word(BigInt.from(paramSet))]));
    final encoded = Abi.bytesAt(data, 0);
    if (encoded.isEmpty) throw StateError('Parameter set $paramSet is not registered on the coordinator');
    // `abi.encode((uint256 degree, uint256 plaintext, uint256[] moduli, bytes))`: a dynamic tuple.
    final base = Abi.uintAt(encoded, 0).toInt() ~/ 32;
    final modOffset = base + Abi.uintAt(encoded, base + 2).toInt() ~/ 32;
    final count = Abi.uintAt(encoded, modOffset).toInt();

    return RegisteredParams(
      Abi.uintAt(encoded, base),
      Abi.uintAt(encoded, base + 1),
      [for (var i = 0; i < count; i++) Abi.uintAt(encoded, modOffset + 1 + i)],
    );
  }

  /// `CRISPProgram.inputCommitmentDeadline`: the last second an input commitment is accepted.
  Future<int> commitmentDeadline(BigInt e3Id) async =>
      Abi.uintAt(await rpc.call(config.program, Abi.calldata('0x795e008b', [Abi.word(e3Id)])), 0).toInt();

  Future<RoundData> roundData(BigInt e3Id) async {
    final data = await rpc.call(config.program, Abi.calldata('0x0720da52', [Abi.word(e3Id)]));

    return RoundData(
      Abi.uintAt(data, 0),
      Abi.uintAt(data, 2).toInt(),
      Abi.uintAt(data, 3).toInt(),
      Abi.uintAt(data, 5).toInt(),
    );
  }

  /// The commitment the program stored for entry `index` of `slot`: all zero when there is none.
  Future<String> inputCommitmentOf(BigInt e3Id, String slot, int index) async => Abi.bytes32At(
        await rpc.call(config.program, Abi.calldata('0x8dab4a37', [Abi.word(e3Id), Abi.addressWord(slot), Abi.word(BigInt.from(index))])),
        0,
      );

  /// `CRISPProgram.votingPowerOf`: the spendable voting power of a slot in an on-chain-census round.
  Future<BigInt> votingPowerOf(BigInt e3Id, String slot) async => Abi.uintAt(
        await rpc.call(config.program, Abi.calldata('0xc28fe7d5', [Abi.word(e3Id), Abi.addressWord(slot)])),
        0,
      );

  /// `CRISPProgram.ballotDigest`, to check the digest computed locally.
  Future<String> ballotDigest(BigInt e3Id, String slot, String ctCommitment) async {
    final commitment = Uint8List.fromList(List.generate(32, (i) => int.parse(ctCommitment.substring(2 + 2 * i, 4 + 2 * i), radix: 16)));
    final data = await rpc.call(config.program, Abi.calldata('0xf45e9f17', [Abi.word(e3Id), Abi.addressWord(slot), commitment]));

    return Abi.bytes32At(data, 0);
  }

  /// The decrypted tally, or `null` while the round has no plaintext output (the call reverts).
  Future<List<BigInt>?> decodeTally(BigInt e3Id) async {
    final Uint8List data;
    try {
      data = await rpc.call(config.program, Abi.calldata('0x527350af', [Abi.word(e3Id)]));
    } on RpcException {
      return null;
    }
    final offset = Abi.uintAt(data, 0).toInt() ~/ 32;
    final count = Abi.uintAt(data, offset).toInt();

    return [for (var i = 0; i < count; i++) Abi.uintAt(data, offset + 1 + i)];
  }

  /// `InputCommitted(e3Id, inputId, slotAddress, ...)` of `CRISPProgram`: emitted by `publishInput`.
  static const _inputCommittedTopic = '0xa0221453453c8053425dbeb259099539a12e0ce6ef8ed52e02f934898d6ac996';

  /// The `publishInput` transaction of a slot's ballot, found in the program's logs of the blocks before `finalizeTx` was mined (the
  /// two transactions are a few blocks apart). `null` when no log matches. The newest match wins: a slot may have voted before.
  Future<String?> publishInputTx(BigInt e3Id, String slot, String finalizeTx) async {
    final receipt = await rpc.receipt(finalizeTx);
    if (receipt == null) return null;
    final block = int.parse((receipt['blockNumber'] as String).substring(2), radix: 16);
    final logs = await rpc.request('eth_getLogs', [
      {
        'address': config.program,
        'fromBlock': '0x${(block > 5000 ? block - 5000 : 0).toRadixString(16)}',
        'toBlock': '0x${block.toRadixString(16)}',
        'topics': [_inputCommittedTopic, '0x${toHex(Abi.word(e3Id))}', null, '0x${toHex(Abi.addressWord(slot))}'],
      }
    ]) as List;
    if (logs.isEmpty) return null;

    return (logs.last as Map<String, dynamic>)['transactionHash'] as String?;
  }

  Future<int> now() => rpc.latestTimestamp();
}
