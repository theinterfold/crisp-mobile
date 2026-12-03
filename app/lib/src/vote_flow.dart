import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart' show Uint64List;

import 'config.dart';
import 'crisp_chain.dart';
import 'crisp_server.dart';
import 'eth_rpc.dart';
import 'rust/api/crisp.dart';
import 'srs.dart';
import 'submissions.dart';

/// Why the app cannot vote right now, in words for the voter.
class VoteBlocked implements Exception {
  VoteBlocked(this.message);
  final String message;

  @override
  String toString() => message;
}

/// A round with everything the voter's screen needs.
class RoundView {
  RoundView({
    required this.e3Id,
    required this.server,
    required this.e3,
    required this.stage,
    required this.now,
    required this.commitmentDeadline,
    required this.census,
    required this.eligible,
    required this.balance,
  });

  final BigInt e3Id;
  final RoundState? server;
  final E3Record e3;
  final String stage;

  /// The chain's clock, in seconds.
  final int now;
  final int? commitmentDeadline;
  final Census census;
  final bool eligible;

  /// The voter's balance in the census (`Merkle`) or spendable voting power (`Onchain`).
  final String? balance;

  bool get windowOpen => now >= e3.inputWindowStart && commitmentDeadline != null && now < commitmentDeadline!;
  bool get acceptingInputs => stage == 'KeyPublished' && windowOpen;
  bool get finished => stage == 'CiphertextReady' || stage == 'Complete' || stage == 'Failed';
}

/// A round as a list row shows it.
class RoundSummary {
  RoundSummary({required this.stage, required this.start, required this.end, required this.deadline, required this.now});
  final String stage;
  final int start;
  final int end;
  final int? deadline;

  /// The chain's clock, in seconds.
  final int now;
}

/// How many Ethereum ballots are being made. The Sepolia ballot's proofs peak at about 4 GiB of the app's memory, so the app frees what
/// it can meanwhile: it stops the Aztec engine's WebView and starts it again afterwards (see `HomePage`).
abstract final class BallotProving {
  static final count = ValueNotifier<int>(0);
}

/// One step of casting a ballot: `step` of `total`, with a label.
class VoteProgress {
  const VoteProgress(this.step, this.total, this.label);
  final int step;
  final int total;
  final String label;

  double get fraction => step / total;
}

/// A ballot that left the phone.
class SentBallot {
  SentBallot(this.submission, this.status, this.timings);
  final Submission submission;
  final BroadcastStatus status;
  final Timings timings;
}

/// Where a sent ballot stands, as the server and Sepolia report it.
class BallotTracking {
  BallotTracking({required this.availability, required this.selection, required this.txStatus, required this.publishTx});
  final BroadcastStatus? availability;
  final InputSelection? selection;

  /// `null` until a transaction hash is known and mined; `success` or `reverted` after.
  final String? txStatus;

  /// The `publishInput` transaction, which verifies the ballot proof on chain; `null` until it is known.
  final String? publishTx;
}

/// Casts CRISP ballots: reads the round, authenticates what the server supplies against the chain,
/// proves natively and hands the ballot to the server's relay.
class VoteFlow {
  VoteFlow({required this.config, required this.server, required this.chain, SubmissionStore? store})
      : store = store ?? SubmissionStore();

  final CrispConfig config;
  final CrispServer server;
  final CrispChain chain;
  final SubmissionStore store;

  /// Steps of [castVote]: authenticate the key, encrypt, sign, six proof stages, submit.
  static const totalSteps = 10;

  Future<RoundView?> loadRound(String voterAddress, {BigInt? e3Id}) async {
    final id = e3Id ?? await server.currentRound();
    if (id == null) return null;

    final state = await server.roundState(id);
    final e3 = await chain.getE3(id);
    if (e3.program.toLowerCase() != config.program.toLowerCase()) {
      throw VoteBlocked('Round $id belongs to program ${e3.program}, not ${config.program}.');
    }
    final stage = await chain.stage(id);
    final now = await chain.now();
    int? deadline;
    try {
      deadline = await chain.commitmentDeadline(id);
    } on RpcException {
      deadline = null;
    }

    final census = (state?.isOnchainCensus ?? false) ? Census.onchain : Census.merkle;
    var eligible = false;
    String? balance;
    final slot = voterAddress.toLowerCase();
    if (census == Census.onchain) {
      final power = await chain.votingPowerOf(id, slot);
      eligible = power > BigInt.zero;
      balance = power.toString();
    } else if (state != null) {
      try {
        balance = (await server.eligibleAddresses(id))[slot];
        eligible = balance != null;
      } on ServerException {
        // The census is built after the round is registered; until then nobody is eligible.
        eligible = false;
      }
    }

    return RoundView(
      e3Id: id,
      server: state,
      e3: e3,
      stage: stage,
      now: now,
      commitmentDeadline: deadline,
      census: census,
      eligible: eligible,
      balance: balance,
    );
  }

  /// What a list row shows of a round: where it stands and its window. Four reads of Sepolia, no server state.
  Future<RoundSummary> summary(BigInt e3Id) async {
    final e3 = await chain.getE3(e3Id);
    final stage = await chain.stage(e3Id);
    final now = await chain.now();
    int? deadline;
    try {
      deadline = await chain.commitmentDeadline(e3Id);
    } on RpcException {
      deadline = null;
    }
    return RoundSummary(stage: stage, start: e3.inputWindowStart, end: deadline ?? e3.inputWindowEnd, deadline: deadline, now: now);
  }

  /// The preset whose BFV parameters equal the ones the coordinator registered for the round.
  Future<Preset> _presetOf(E3Record e3) async {
    final registered = await chain.registeredParams(e3.paramSet);
    for (final preset in Preset.values) {
      final params = await presetParams(preset: preset);
      if (BigInt.from(params.degree) == registered.degree &&
          params.plaintextModulus == registered.plaintextModulus &&
          _sameModuli(params.moduli, registered.moduli)) {
        return preset;
      }
    }
    throw VoteBlocked('The round uses BFV parameters (set ${e3.paramSet}) that this app has no circuits for.');
  }

  bool _sameModuli(Uint64List native, List<BigInt> registered) {
    if (native.length != registered.length) return false;
    for (var i = 0; i < native.length; i++) {
      if (native[i] != registered[i]) return false;
    }
    return true;
  }

  /// Encrypt, sign and prove a ballot for `option`, then hand it to the server.
  Future<SentBallot> castVote({
    required RoundView round,
    required VoterKey voter,
    required int option,
    required void Function(VoteProgress) onProgress,
  }) async {
    BallotProving.count.value++;
    try {
      return await _castVote(round: round, voter: voter, option: option, onProgress: onProgress);
    } finally {
      BallotProving.count.value--;
    }
  }

  Future<SentBallot> _castVote({
    required RoundView round,
    required VoterKey voter,
    required int option,
    required void Function(VoteProgress) onProgress,
  }) async {
    final state = round.server;
    if (state == null) throw VoteBlocked('The server has no state for this round yet.');
    if (!round.acceptingInputs) throw VoteBlocked('The round is not accepting ballots (stage ${round.stage}).');
    if (!round.eligible) throw VoteBlocked('This voter is not in the census of the round.');
    final e3Id = round.e3Id;
    final slot = voter.address;
    var step = 0;
    void progress(String label) => onProgress(VoteProgress(++step, totalSteps, label));

    progress('Reading and authenticating the committee key');
    final preset = await _presetOf(round.e3);
    final key = await server.committeeKey(e3Id);
    if (key == null) throw VoteBlocked('The server has no committee key for this round yet.');
    final commitment = await committeeKeyCommitment(preset: preset, publicKey: key);
    if (commitment.toLowerCase() != round.e3.committeeKeyCommitment.toLowerCase()) {
      throw VoteBlocked('The committee key from the server does not match the key commitment on Sepolia. Not voting.');
    }

    // A first vote has no head. A re-vote names the head as its parent; the program stores that
    // entry's commitment, so a ciphertext from the server is only used when it reproduces it.
    final head = await server.previousCiphertext(e3Id, slot);
    if (head != null) {
      final stored = await chain.inputCommitmentOf(e3Id, slot, head.index);
      final actual = await ciphertextCommitment(preset: preset, ciphertext: head.ciphertext);
      if (stored.toLowerCase() != actual.toLowerCase()) {
        throw VoteBlocked('The previous ciphertext from the server does not match Sepolia. Not voting.');
      }
    }

    List<String> leaves = const [];
    if (round.census == Census.merkle) leaves = await server.tokenHolderHashes(e3Id);

    progress('Encrypting the ballot');
    final vote = Uint64List(state.numOptions)..[option] = BigInt.one;
    final prepared = await prepareBallot(
      req: BallotRequest(
        preset: preset,
        census: round.census,
        publicKey: key,
        slotAddress: slot,
        vote: vote,
        isMaskVote: false,
        numOptions: state.numOptions,
        previousCiphertext: head?.ciphertext,
        previousIndex: head == null ? null : BigInt.from(head.index),
        balance: round.census == Census.merkle ? round.balance : null,
        merkleLeaves: leaves,
        votingPower: round.census == Census.onchain ? round.balance : null,
      ),
    );

    if (round.census == Census.merkle) {
      // The census the server sent must be the one the program was given.
      final root = BigInt.parse((jsonDecode(prepared.inputsJson) as Map<String, dynamic>)['merkle_root'] as String);
      final onChain = (await chain.roundData(e3Id)).merkleRoot;
      if (onChain == BigInt.zero) throw VoteBlocked('The census root is not on Sepolia yet. Try again in a moment.');
      if (root != onChain) throw VoteBlocked('The census from the server does not match the root on Sepolia. Not voting.');
    }

    progress('Signing the ballot');
    final digest = await ballotDigest(
      chainId: BigInt.from(config.chainId),
      program: config.program,
      e3Id: e3Id.toString(),
      slot: slot,
      ctCommitment: prepared.ctCommitment,
    );
    final onChainDigest = await chain.ballotDigest(e3Id, slot, prepared.ctCommitment);
    if (digest.toLowerCase() != onChainDigest.toLowerCase()) {
      throw VoteBlocked('The ballot digest differs from CRISPProgram.ballotDigest. Not signing.');
    }
    final signature = await signBallot(privateKey: voter.privateKey, digestHex: digest);
    final inputs = await attachSignature(preparedInputsJson: prepared.inputsJson, digestHex: digest, signatureHex: signature);

    await Srs.ensure(onStatus: (m) => onProgress(VoteProgress(step, totalSteps, m)));
    FullProof? proof;
    const labels = {
      ProofStage.witnessEncryption: 'Encryption circuit: witness',
      ProofStage.proveEncryption: 'Encryption circuit: proof',
      ProofStage.witnessBallot: 'Ballot circuit: witness',
      ProofStage.proveBallot: 'Ballot circuit: proof',
      ProofStage.witnessFold: 'Fold circuit: witness',
      ProofStage.proveFold: 'Fold circuit: proof',
    };
    await for (final event in proveFullWithProgress(preset: preset, census: round.census, inputsJson: inputs)) {
      if (event.stage != null) progress(labels[event.stage]!);
      if (event.proof != null) proof = event.proof;
    }
    if (proof == null) throw StateError('The prover ended without a proof.');

    progress('Sending the ballot to the server');
    final input = await encodeSolidityProof(
      foldProof: proof.foldProof,
      foldPublicInputs: proof.foldPublicInputs,
      encryptedVote: prepared.encryptedVote,
      parentIndexPlusOne: prepared.parentIndexPlusOne,
    );
    final status = await server.broadcast(e3Id, input.envelope);
    if (status.status == 'failed_broadcast') {
      throw VoteBlocked('The server refused the ballot: ${status.message ?? 'no reason given'}');
    }

    final submission = Submission(
      e3Id: e3Id.toString(),
      option: option,
      jobId: status.jobId,
      slot: input.slotAddress,
      commitment: input.ciphertextCommitment,
      ciphertextHash: input.ciphertextHash,
      parentIndexPlusOne: input.parentIndexPlusOne.toInt(),
      sentAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
      txHash: status.txHash,
      // While the relay waits for the data-availability receipt, its hash is the `publishInput` transaction.
      publishTxHash: status.status == 'pending_availability' ? status.txHash : null,
    );
    await store.write(submission);

    return SentBallot(submission, status, proof.timings);
  }

  /// Ask the server and Sepolia where a sent ballot stands.
  Future<BallotTracking> track(Submission submission) async {
    BroadcastStatus? availability;
    final jobId = submission.jobId;
    if (jobId != null) availability = await server.availability(jobId);
    final txHash = availability?.txHash ?? submission.txHash;
    var changed = false;
    if (txHash != null && txHash != submission.txHash) {
      submission.txHash = txHash;
      changed = true;
    }
    if (availability?.status == 'pending_availability' && txHash != null && submission.publishTxHash != txHash) {
      submission.publishTxHash = txHash;
      changed = true;
    }
    // Once the receipt is recorded the server reports `finalizeInput`; the `publishInput` transaction is then in the program's logs.
    if (availability?.status == 'success' && submission.publishTxHash == null && txHash != null) {
      try {
        submission.publishTxHash = await chain.publishInputTx(BigInt.parse(submission.e3Id), submission.slot, txHash);
        changed = submission.publishTxHash != null || changed;
      } catch (_) {
        // The explorer link is a convenience; the next refresh tries again.
      }
    }
    if (changed) await store.write(submission);

    final selection = await server.selection(
      BigInt.parse(submission.e3Id),
      slot: submission.slot,
      commitment: submission.commitment,
      ciphertextHash: submission.ciphertextHash,
      parentIndexPlusOne: submission.parentIndexPlusOne,
    );

    String? txStatus;
    if (txHash != null) {
      final receipt = await chain.rpc.receipt(txHash);
      if (receipt != null) txStatus = receipt['status'] == '0x1' ? 'success' : 'reverted';
    }

    return BallotTracking(availability: availability, selection: selection, txStatus: txStatus, publishTx: submission.publishTxHash);
  }

  /// The decrypted tally: from the program when the round has plaintext, else from the server.
  Future<List<BigInt>?> tally(BigInt e3Id) async {
    final onChain = await chain.decodeTally(e3Id);
    if (onChain != null) return onChain;

    return (await server.result(e3Id))?.tally;
  }
}

/// Used by the screens to show hashes shortened.
String shorten(String value, {int head = 10, int tail = 8}) =>
    value.length <= head + tail + 1 ? value : '${value.substring(0, head)}…${value.substring(value.length - tail)}';
