import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart' show Uint64List;
import 'package:http/http.dart' as http;

import '../crisp_server.dart';
import '../hex.dart';
import '../rust/api/crisp.dart';
import '../srs.dart';
import 'aztec_config.dart';
import 'aztec_store.dart';
import 'background_work.dart';
import 'engine.dart';
import 'param_sets.dart';
import 'passport_event_gate.dart';
import 'passport_link.dart';
import 'pending_action.dart';
import 'poll_models.dart';
import 'slot_head.dart';

/// Why the app cannot register or vote right now, in words for the voter.
class PollBlocked implements Exception {
  PollBlocked(this.message);
  final String message;

  @override
  String toString() => message;
}

/// The deployment the board names: the CRISP program on Ethereum and the Aztec contract it is wired to.
class Deployment {
  Deployment(this.program, this.interfold, this.aztecContract);
  final String program;
  final String interfold;
  final String aztecContract;
}

/// How the CRISP server is wired for rounds collected on Aztec (`GET voting/remote-input/config`).
class ServerWiring {
  ServerWiring(this.program, this.aztecContract, this.signer, this.stagingMaxRequests);
  final String program;
  final String aztecContract;
  final String signer;
  final int stagingMaxRequests;
}

/// The part of the engine start that is running ("Starting the Aztec engine"), and since when.
class StartStep {
  StartStep(this.label, {this.note}) : since = DateTime.now();
  final String label;
  final DateTime since;

  /// Something to keep saying while later parts run, such as the wallet store falling back to memory.
  final String? note;

  String get text => note == null ? label : '$label ($note)';
}

/// The poll flow: polls from Ethereum, rounds from Aztec's public logs, registration with ZKPassport and ballots on Aztec.
/// Everything that touches Aztec runs in the [AztecEngine]; the ballot's proofs are made by `crisp_core`.
class AztecPolls {
  AztecPolls({
    required this.config,
    required this.engine,
    AztecSecrets? secrets,
    PollMemoryStore? memory,
    PendingActions? pending,
    http.Client? client,
  })  : secrets = secrets ?? AztecSecrets(namespace: config.storageNamespace),
        memory = memory ?? PollMemoryStore(namespace: config.storageNamespace),
        pending = pending ?? PendingActions(namespace: config.storageNamespace),
        server = CrispServer(config.serverUrl, client: client),
        _http = client ?? http.Client() {
    engine.onStopped = _forgetEngine;
    // What the platform does for background work, and whether the page keeps answering, go to the same trace as the engine's own lines.
    BackgroundService.instance
      ..trace = engine.trace
      ..onActiveChanged = engine.watchPage;
  }

  /// The engine was torn down: its account, worker and wallet are gone, and the next [connect] makes them again.
  void _forgetEngine() {
    _workerReady = false;
    _address = null;
    _connecting = null;
    step.value = null;
  }

  final AztecPollConfig config;
  final AztecEngine engine;
  final AztecSecrets secrets;
  final PollMemoryStore memory;

  /// What unfinished actions saved, to resume them (see `pending_action.dart`).
  final PendingActions pending;
  final CrispServer server;
  final http.Client _http;

  Deployment? _deployment;
  bool _workerReady = false;
  String? _address;
  Future<String>? _connecting;

  /// The part of the engine start that is running; `null` when none is. The engine starts when the app opens (see [connect]).
  final step = ValueNotifier<StartStep?>(null);

  /// Why the last engine start failed; the next [connect] starts it again.
  Object? startError;
  String? _note;

  void _setStep(String label) {
    if (label.startsWith('The wallet store did not open')) {
      _note = 'the wallet store did not open; using a temporary one';
      step.value = StartStep(label);
    } else {
      step.value = StartStep(label, note: _note);
    }
  }

  Future<Deployment> deployment() async {
    final cached = _deployment;
    if (cached != null) return cached;
    await engine.ensureStarted();
    final json = await engine.call('l1.deployment');
    return _deployment = Deployment(json['program'] as String, json['interfold'] as String, json['aztecContract'] as String);
  }

  /// The e3 ids of the polls of the board, newest first.
  Future<List<BigInt>> roundIds() async {
    await engine.ensureStarted();
    final board = (await engine.callRaw('l1.boardRounds', const {}, const Duration(minutes: 2)) as List<dynamic>).map((id) => BigInt.parse(id as String));
    return board.toList()..sort((a, b) => b.compareTo(a));
  }

  /// One round with the rules from Ethereum and, for a poll of the board, its title and options.
  Future<Poll> loadRound(BigInt e3Id, {bool withScope = false}) async {
    await engine.ensureStarted();
    return Poll.fromJson(await engine.call('l1.round', {'e3Id': e3Id.toString(), 'withScope': withScope}, const Duration(minutes: 2)));
  }

  Future<void> _initWorker() async {
    if (_workerReady) return;
    await engine.ensureStarted();
    final deployment = await this.deployment();
    await engine.call('init', {
      'nodeUrl': config.aztecNodeUrl,
      'aztecContract': deployment.aztecContract,
      'interfold': deployment.interfold,
      // Our own fee payer, with tickets from the CRISP server: always on mainnet, on the testnet only when `TESTNET_FEE_FPC` is set (else Aztec's SponsoredFPC pays).
      if (config.feeFpc != null) 'feeFpc': config.feeFpc,
      if (config.feeFpc != null) 'feeTicketUrl': config.feeTicketUrl,
    });
    _workerReady = true;
  }

  /// What Aztec's public logs say about a poll's round. No wallet is needed.
  Future<AztecRoundStatus> roundStatus(Poll poll) async {
    await _initWorker();
    return AztecRoundStatus.fromJson(await engine.call('roundLogs', {'e3Id': poll.e3Id.toString()}, const Duration(minutes: 3)));
  }

  /// The `InputCommitted` entries of `slot`, from Aztec's public logs.
  Future<List<SlotEntry>> slotEntries(BigInt e3Id, String slot) async {
    final answer = await engine.call('slotEntries', {'e3Id': e3Id.toString(), 'slot': slot});
    return [for (final entry in answer['entries'] as List<dynamic>) SlotEntry.fromJson(entry as Map<String, dynamic>)];
  }

  /// The ciphertext of a slot entry, from the first place that has bytes matching its logged hash: the server's staged copy (served
  /// whoever staged it, before Aztec proves the epoch), the server's proven head, this phone's own copy. The requests do not depend on
  /// what this phone holds, so the server cannot tell a mask from a re-vote by which of them are made.
  Future<Uint8List?> _bytesOfEntry(Poll poll, String slot, SlotEntry entry, PollMemory memory) async {
    Future<bool> matches(Uint8List bytes) async => bytes.isNotEmpty && (await keccak256Hex(data: bytes)).toLowerCase() == entry.encryptedVoteHash;
    final staged = await server.stagedCiphertext(poll.e3Id, entry.encryptedVoteHash);
    if (staged != null && await matches(staged)) return staged;
    final proven = await server.previousCiphertext(poll.e3Id, slot).then<SlotHead?>((head) => head, onError: (Object _) => null);
    if (proven != null && await matches(proven.ciphertext)) return proven.ciphertext;
    final local = memory.ciphertexts[entry.encryptedVoteHash];
    if (local != null) {
      final bytes = fromHex(local);
      if (await matches(bytes)) return bytes;
    }
    return null;
  }

  /// Where `slot` stands for its next input: the end of its chain of entries whose ciphertext re-commits to the logged commitment (exactly how
  /// the tally picks the head, so a poisoned entry cannot make a ballot name the wrong parent), and the guard `cast` carries. Throws
  /// [SlotHeadUnavailable] when an entry that could decide the head has bytes nowhere this phone can read.
  Future<SlotState> slotState(Poll poll, String slot, Preset preset, {PollMemory? memory}) async {
    final entries = await slotEntries(poll.e3Id, slot);
    final kept = memory ?? await this.memory.read(poll.e3Id);
    return resolveSlotState(
      entries,
      bytesOf: (entry) => _bytesOfEntry(poll, slot, entry, kept),
      commitmentOf: (bytes) => ciphertextCommitment(preset: preset, ciphertext: bytes),
    );
  }

  /// Starts the embedded wallet (the PXE) with this phone's Aztec account and returns the account's address. The first start makes the
  /// account and keeps its keys in the OS keystore. The app calls it when it opens, so the engine is ready before a registration or a vote
  /// needs it; those call it again and share that start (or retry it, if it failed). [onStep] hears the part that is running.
  Future<String> connect({void Function(StartStep)? onStep}) async {
    void relay() {
      final current = step.value;
      if (current != null) onStep!(current);
    }

    if (onStep != null) {
      step.addListener(relay);
      relay();
    }
    try {
      return await (_connecting ??= _connect().catchError((Object error) {
        _connecting = null;
        startError = error;
        throw error;
      }));
    } finally {
      if (onStep != null) step.removeListener(relay);
    }
  }

  Future<String> _connect() async {
    if (_address != null) return _address!;
    startError = null;
    _note = null;
    final parts = engine.progress.where((p) => p.phase == 'connect').listen((p) => _setStep(p.detail ?? 'Starting the Aztec engine'));
    try {
      // The engine's proofs are made by the native Barretenberg, which needs the SRS before the first one.
      _setStep('Checking the proving parameters');
      await Srs.ensure(onStatus: _setStep);
      _setStep('Starting the Aztec engine');
      await _initWorker();
      final keys = await secrets.account();
      final result = await engine.call('connect', {'account': keys?.toJson()}, const Duration(minutes: 5));
      final generated = result['generatedAccount'] as Map<String, dynamic>?;
      if (generated != null) await secrets.saveAccount(AztecAccountKeys.fromJson(generated));
      debugPrint('[polls] aztec account ${result['address']} (persistent store: ${result['persistent']}, ${result['timings']})');
      return _address = result['address'] as String;
    } finally {
      await parts.cancel();
      step.value = null;
    }
  }

  Future<ServerWiring> serverWiring() async {
    final response = await _http.get(Uri.parse('${config.serverUrl}/voting/remote-input/config')).timeout(const Duration(seconds: 30));
    if (response.statusCode != 200) throw ServerException('voting/remote-input/config', response.statusCode, response.body);
    final json = jsonDecode(response.body) as Map<String, dynamic>;
    if (json['kind'] != 'aztec') throw PollBlocked('The CRISP server at ${config.serverUrl} runs rounds of kind "${json['kind']}", not Aztec.');
    final deployment = await this.deployment();
    if ((json['program'] as String).toLowerCase() != deployment.program.toLowerCase()) {
      throw PollBlocked("The CRISP server serves program ${json['program']}, but this poll board requests rounds from ${deployment.program}.");
    }
    if (BigInt.parse(json['aztec_contract'] as String) != BigInt.parse(deployment.aztecContract)) {
      throw PollBlocked('The CRISP server is wired to a different Aztec contract than the CRISP program on Ethereum.');
    }
    return ServerWiring(json['program'] as String, json['aztec_contract'] as String, json['signer'] as String, (json['staging_max_requests'] as num).toInt());
  }

  /// The phone's slot for the poll, and whether it is registered on Aztec.
  Future<SlotKey?> registeredSlot(Poll poll, AztecRoundStatus status) async {
    final key = await secrets.slotKey(poll.e3Id);
    return key != null && status.isRegistered(key.address) ? key : null;
  }

  final _confirming = <String, Future<VoteConfirmation>>{};

  /// The staging passes used for the poll: the larger of the two counts this phone keeps (the poll memory file and the keystore entry next to
  /// the slot key), so a restore that brought back only one of them does not start the counter again from zero.
  Future<int> stagingUsed(BigInt e3Id) async => combineStagingUsed((await memory.read(e3Id)).stagingUsed, await secrets.stagingUsed(e3Id));

  /// Consumes staging pass [counter] before it is staged with: a refused or lost staging used it.
  Future<void> takeStagingPass(BigInt e3Id, int counter) async {
    await secrets.raiseStagingUsed(e3Id, counter + 1);
    await memory.update(e3Id, (m) {
      if (m.stagingUsed < counter + 1) m.stagingUsed = counter + 1;
    });
  }

  /// Follows one ballot (a vote or a mask) the node accepted until a receipt settles it, and records the outcome per transaction in the
  /// phone's memory. One follower per transaction, whoever asks (the session that sent it, or the poll page after a restart).
  ///
  /// Only a receipt decides: included, or failed (the node dropped it, or it reverted). Everything else (a deadline, a node call that fails,
  /// an engine that was stopped or is starting again) leaves the ballot as it is and asks again later, sooner at first.
  Future<VoteConfirmation> confirmBallot(BigInt e3Id, String tx) {
    final running = _confirming[tx];
    if (running != null) return running;
    // A block body: `Map.remove` returns the future being completed, and `whenComplete` waits for a future its callback returns, so an expression
    // body would make this future wait for itself and never complete.
    final follow = _follow(e3Id, tx).whenComplete(() {
      _confirming.remove(tx);
    });
    return _confirming[tx] = follow;
  }

  Future<VoteConfirmation> _follow(BigInt e3Id, String tx) async {
    final result = await awaitReceipt(tx);
    // The receipt is in; only this phone's own bookkeeping can still fail (a full disk, a locked store). It is tried again with the receipt
    // already in hand, so a temporary failure never turns an included transaction into an error.
    await _finalize(e3Id, tx, result);
    return result;
  }

  Future<void> _finalize(BigInt e3Id, String tx, VoteConfirmation result) async {
    var pause = const Duration(seconds: 1);
    for (var attempt = 1;; attempt++) {
      try {
        await memory.update(e3Id, (m) => m.hasMask(tx) ? m.settleMask(tx, result.outcome) : m.settleVote(tx, result.outcome));
        // Settled: what the action kept to resume itself (the proofs, the option, the proven transaction) is not needed any more. Only
        // the action this receipt settled: a later action of the poll is not touched.
        final saved = await pending.store.read('$e3Id');
        if (saved != null && saved.txHash == tx) await pending.settle(saved);
        return;
      } catch (cause) {
        debugPrint('[polls] could not record the receipt of $tx (attempt $attempt): $cause');
        if (attempt >= 5) rethrow;
        await Future<void>.delayed(pause);
        pause *= 2;
      }
    }
  }

  /// Follows a transaction the node accepted until a receipt settles it: included, or failed. Everything else (a deadline, a node call that
  /// fails, an engine that was stopped or is starting again) asks again later, sooner at first.
  Future<VoteConfirmation> awaitReceipt(String tx) async {
    var pause = const Duration(seconds: 5);
    while (true) {
      try {
        // The engine may have been restarted since the last attempt: the worker needs its node address again.
        await _initWorker();
        final result = await engine.call('confirm', {'txHash': tx, 'timeoutSec': 120}, const Duration(minutes: 3));
        final state = result['state'];
        if (state == 'included' || state == 'failed') {
          return VoteConfirmation(state == 'included' ? VoteOutcome.included : VoteOutcome.failed, blockNumber: result['blockNumber'] as int?, reason: result['error'] as String?);
        }
        debugPrint('[polls] transaction $tx is not settled yet: ${result['error']}');
      } catch (cause) {
        debugPrint('[polls] confirming $tx did not finish: $cause');
      }
      await Future<void>.delayed(pause);
      if (pause < const Duration(minutes: 1)) pause *= 2;
    }
  }

  // -----------------------------------------------------------------------------------------------------------
  // Resuming unfinished actions (see pending_action.dart)
  // -----------------------------------------------------------------------------------------------------------

  /// Runs [body] with the engine saving every transaction it proves for [owner] into its pending action before the worker may send it: the
  /// transaction and its hash in one write, and only while the record is still [owner]'s. [body] gets the action's id to give the command,
  /// which the worker puts on every checkpoint it makes; one for another action is refused.
  ///
  /// One transaction command at a time: the saver, and the worker's checkpoint and send mode, belong to the command that is running, so a
  /// second one (a cast during a registration) waits for the first to end instead of saving its transaction into the other's record.
  /// The worker's `ack` is not a transaction command and is never held up by this.
  Future<T> withTxCheckpoints<T>(PendingAction owner, Future<T> Function(String actionId) body, {String what = 'a transaction', void Function(String waitingFor)? onWait}) {
    final earlier = _txRunning;
    if (earlier != null) {
      engine.trace('$what waits for $earlier to be sent');
      onWait?.call(earlier);
    }
    final done = _txTail.then((_) async {
      _txRunning = what;
      engine.onTxProven = (tx) async {
        // The worker says which action its command works for. A checkpoint of another one (the command of an action that timed out here
        // and still runs in the worker) is not saved under this one, and not acknowledged.
        if (tx.actionId != owner.id) throw StateError('The proven transaction belongs to another action than the one that holds the queue.');
        // The transaction and its hash in one write, and only while the record is still this action's.
        if (!await pending.store.checkpointTx(owner, tx.txBase64, tx.txHash, tx.expiresAt)) {
          throw StateError('The action no longer owns its saved record, so the transaction is not saved.');
        }
      };
      // A fee ticket the worker is issued goes into the action's secrets (with its account) before the transaction is built.
      engine.onTicketIssued = (issued) async {
        if (issued.actionId != owner.id) throw StateError('The fee ticket belongs to another action than the one that holds the queue.');
        if (!await keepTicket(owner, issued.ticket, issued.account)) throw StateError('The action no longer owns its saved record, so the ticket is not saved.');
      };
      try {
        return await body(owner.id);
      } finally {
        engine.onTxProven = null;
        engine.onTicketIssued = null;
        _txRunning = null;
        engine.trace('$what: the transaction lock is released');
      }
    });
    _txTail = done.then((_) {}, onError: (Object _) {});
    return done;
  }

  /// Keeps [ticket] and the [account] it is for in the secrets of [owner] (still the poll's record): a retry or a resume reuses them while the ticket
  /// lives, because the server answers "still valid" to a second request for the same credential. Returns false when the record is gone.
  Future<bool> keepTicket(PendingAction owner, Map<String, dynamic> ticket, Map<String, dynamic> account) => pending.exclusive(() async {
    final current = await pending.store.read(owner.key);
    if (current == null || current.id != owner.id) return false;
    final secret = await pending.readSecrets(owner) ?? <String, dynamic>{};
    secret['ticket'] = ticket;
    secret['ticketAccount'] = account;
    await pending.secrets.write(owner.secretKey, secret);
    return true;
  });

  /// The ticket (and account) [owner] kept, or null when there is none or it expires within [ticketMargin] (the worker then asks anew).
  Future<({Map<String, dynamic> ticket, Map<String, dynamic> account})?> keptTicket(PendingAction owner) async {
    final secret = await pending.readSecrets(owner);
    final ticket = secret?['ticket'];
    final account = secret?['ticketAccount'];
    if (ticket is! Map<String, dynamic> || account is! Map<String, dynamic>) return null;
    final expiresAt = int.tryParse('${ticket['expiresAt']}');
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    if (expiresAt == null || expiresAt - now <= ticketMargin.inSeconds) return null;
    return (ticket: ticket, account: account);
  }

  /// Forgets the kept ticket (the chain said it was spent): the next attempt asks the server anew, which decides. Its account goes too, which a
  /// cast makes per attempt; a registration's own account stays under `account`, because its proof is bound to it.
  Future<void> dropTicket(PendingAction owner) => pending.exclusive(() async {
    final secret = await pending.readSecrets(owner);
    if (secret == null || !secret.containsKey('ticket')) return;
    secret
      ..remove('ticket')
      ..remove('ticketAccount');
    await pending.secrets.write(owner.secretKey, secret);
  });

  /// What the transaction command that holds the one-at-a-time lock is ("your registration"), or `null`.
  String? _txRunning;

  final _ballotTails = <String, Future<void>>{};
  final _ballotRunning = <String>{};

  /// Runs [body] (a whole vote or mask of the poll [key]) after the earlier one of the same poll has ended. Two ballots of one poll never run
  /// together: a second started while the first is still being made or sent (the first looked stopped, the voter pressed vote again) waits,
  /// then reads the saved state the first left, so it carries on from it (or only follows its transaction) and never proves and sends a second
  /// ballot beside it. [onWait] is told when it has to wait.
  Future<T> afterEarlierBallot<T>(String key, Future<T> Function() body, {void Function()? onWait}) {
    if (_ballotRunning.contains(key)) {
      engine.trace('a ballot of poll $key waits for the earlier one of the same poll');
      onWait?.call();
    }
    _ballotRunning.add(key);
    final earlier = _ballotTails[key] ?? Future.value();
    final done = earlier.then((_) => body());
    final tail = done.then((_) {}, onError: (Object _) {});
    _ballotTails[key] = tail;
    return done.whenComplete(() {
      if (identical(_ballotTails[key], tail)) {
        _ballotTails.remove(key);
        _ballotRunning.remove(key);
      }
    });
  }

  Future<void> _txTail = Future.value();

  /// What to do with the proven transaction an action kept before it was stopped: [TxResume.follow] when the node has it (it was sent, or
  /// is sent now), [TxResume.proveAgain] when it can no longer be mined or the node refuses it. The node's receipt decides first, so a
  /// transaction that was sent is never sent again and never replaced: no second ballot.
  Future<TxResume> resumeProvenTx(PendingAction action) async {
    var pause = const Duration(seconds: 15);
    while (true) {
      // `null`: the transaction may still reach a block (it could not be sent again, or the send did not answer, and it can be mined until
      // its include-by time). It is not replaced before then; the node is asked again, and follows it if it shows up.
      final verdict = await _askNode(action);
      if (verdict != null) return verdict;
      await Future<void>.delayed(pause);
      if (pause < const Duration(minutes: 2)) pause *= 2;
    }
  }

  /// Asks the node once about the proven transaction [action] saved: [TxResume.follow] when it has it (or took it now), [TxResume.proveAgain]
  /// when it can no longer be mined or the node refuses it, `null` when neither is known yet. Throws when the node could not be asked.
  ///
  /// The worker sends it through a client of its own, outside the checkpointing of the transaction commands, so this needs no turn in the
  /// transaction queue and can never be saved into the record of the action that holds the queue.
  Future<TxResume?> _askNode(PendingAction action) async {
    final tx = await pending.store.readTx(action.key);
    await _initWorker();
    final result = await engine.call('resumeTx', {'txHash': action.txHash, 'tx': tx ?? '', 'expiresAt': action.txExpiresAt}, const Duration(minutes: 3));
    final state = result['state'] as String;
    engine.trace('resume: transaction ${(action.txHash ?? '').substring(0, 10)}… is $state${result['error'] == null ? '' : ' (${result['error']})'}');
    if (state == 'uncertain') return null;
    return state == 'known' || state == 'sent' ? TxResume.follow : TxResume.proveAgain;
  }

  /// The unfinished vote or mask of the poll as a session ready to continue it, or `null` when there is none. One whose transaction the node
  /// already has (phase `sent`) is included: its session only follows the receipt, and behaves as it did when the ballot was sent, so a
  /// ballot that lost the race for its slot is made again with the saved option, and any other failure is shown ([CastSession._watch]).
  Future<CastSession?> resumeCast(Poll poll) async {
    final saved = await pending.store.read('${poll.e3Id}');
    if (saved == null || !saved.isCast) return null;
    final secret = await pending.readSecrets(saved);
    if (saved.kind == PendingKind.vote) {
      final option = secret?['option'] as int?;
      if (option == null) {
        // The keystore no longer has the option: the saved vote cannot be finished. A transaction it may already have sent is followed
        // to its receipt before the record is dropped: the hash is the only reference to it.
        if (saved.txHash != null) {
          unawaited(_settleOrphan(saved).catchError((Object cause) => debugPrint('[polls] could not follow the transaction of a saved vote without its option: $cause')));
        } else {
          await pending.settle(saved);
        }
        return null;
      }
      return CastSession(this, poll, option: option, resuming: true);
    }
    final own = await secrets.slotKey(poll.e3Id);
    return CastSession(this, poll, maskTarget: own != null && saved.slot == own.address ? MaskTarget.self : MaskTarget.random, resuming: true);
  }

  /// A saved ballot whose option is gone from the keystore: follows its transaction when the node has it (or is given it again), then forgets it.
  Future<void> _settleOrphan(PendingAction saved) async {
    if (await resumeProvenTx(saved) == TxResume.follow) await awaitReceipt(saved.txHash!);
    await pending.settle(saved);
  }

  /// Forgets what an unfinished action of the poll saved (its proofs, option and proven transaction). A staging pass it spent stays spent.
  ///
  /// An action whose transaction hash is saved may have been sent: its hash can be the phone's only reference to a transaction the node
  /// accepted whose answer was lost. It is discarded only when the node says it can no longer be mined (past its include-by time, or refused
  /// by the node); while the node has it, or does not say, or cannot be asked, nothing is removed and a [PollBlocked] says why. An action not
  /// yet proven has no transaction and goes at once.
  ///
  /// With [actionId], only that action: a record that belongs to another action by now (a mask that began meanwhile) is left alone.
  Future<void> discardPending(BigInt e3Id, {String? actionId}) async {
    final key = '$e3Id';
    final saved = await pending.store.read(key);
    if (saved == null) {
      await pending.reconcile(key);
      return;
    }
    if (actionId != null && saved.id != actionId) return;
    if (saved.txHash != null) {
      final TxResume? verdict;
      try {
        verdict = await _askNode(saved);
      } catch (cause) {
        throw PollBlocked('The Aztec node could not be reached, so it is not known whether your transaction was sent. Your progress is kept and the transaction is checked again when you try again. ($cause)');
      }
      if (verdict == TxResume.follow) {
        throw PollBlocked('Your transaction is with the Aztec node. It is not replaced: try again to follow it to its block.');
      }
      if (verdict == null) {
        throw PollBlocked('The Aztec node does not say yet whether it has your transaction, and it can still reach a block. Your progress is kept: try again later.');
      }
    }
    await pending.settle(saved);
  }

  /// A registration's receipt says it was included: removes the saved registration (its proof, its transaction), but only the record that
  /// is still the registration's, with this transaction. The receipt can arrive after a cast began and saved its ballot under the same key
  /// (the slot shows as registered before the receipt wait ends): that record, its transaction and its secrets are the ballot's.
  Future<bool> settleRegistration(String key, String hash) async {
    final saved = await pending.store.read(key);
    if (saved == null || saved.kind != PendingKind.registration || (saved.txHash != null && saved.txHash != hash)) return false;
    return pending.settle(saved);
  }

  /// A registration's receipt says it was not included: the saved registration goes back to "proof kept", to register again with it. Only
  /// the record that is still the registration's, with this transaction. Returns whether it was reset.
  Future<bool> reopenRegistration(String key, String hash) async {
    final reset = await pending.store.update(
      key,
      (saved) {
        saved
          ..phase = PendingPhase.proved
          ..txHash = null
          ..txExpiresAt = null;
      },
      where: (saved) => saved.kind == PendingKind.registration && saved.txHash == hash,
    );
    return reset != null;
  }

  /// Follows every vote and mask of the poll that no receipt has settled (after the app was closed, say), and cleans up after one whose
  /// receipt was recorded but whose saved action was not removed (the app stopped in between). Completes when they are all settled, at once
  /// if there are none; returns how many it followed.
  Future<int> resumeConfirmations(BigInt e3Id) async {
    final key = '$e3Id';
    final remembered = await memory.read(e3Id);
    final saved = await pending.store.read(key);
    final following = {...remembered.pendingBallots};
    // Secrets no record names (an interrupted save or removal) go, with a saved action or without one.
    await pending.reconcile(key);
    if (saved != null && saved.isCast && saved.txHash != null && (saved.phase == PendingPhase.sent || saved.phase == PendingPhase.txProven)) {
      final hash = saved.txHash!;
      if (remembered.hasBallot(hash) && !following.contains(hash)) {
        // A receipt already recorded in the poll's memory for the saved transaction: only the saved action is left to remove. That holds
        // whichever step the record stopped at: a stop after the ballot was recorded and before the record moved to "sent" leaves it at
        // "transaction proven", and it would otherwise block the voter's next vote or mask as an unfinished send.
        await pending.settle(saved);
      } else if (saved.phase == PendingPhase.sent) {
        // Its receipt is still awaited, and its session ([resumeCast]) follows it: the session reads the option and the head of the slot
        // that a failed ballot needs to be made again, which the receipt's bookkeeping removes. A transaction only proven, with no terminal
        // record, takes the recovery of [resumeCast] too, which asks the node first.
        following.remove(hash);
      }
    }
    await Future.wait([for (final tx in following) confirmBallot(e3Id, tx)]);
    return following.length;
  }

  RegistrationSession registration(Poll poll) => RegistrationSession(this, poll);

  CastSession cast(Poll poll, int option) => CastSession(this, poll, option: option);

  CastSession mask(Poll poll, MaskTarget target) => CastSession(this, poll, maskTarget: target);
}

/// What became of a proven transaction kept by an action that was stopped.
enum TxResume { follow, proveAgain }

/// Whose slot a mask is added to (`MaskTarget` of the web app's vote panel).
enum MaskTarget { random, self }

/// The slot a mask is added to: this phone's own, or a uniformly random registered one (this phone's included, as on the web: a mask
/// is cover, and any registered slot may receive one). [random] is injectable for tests.
String maskSlot(MaskTarget target, {required String? ownSlot, required List<String> members, Random? random}) {
  switch (target) {
    case MaskTarget.self:
      if (ownSlot == null) throw PollBlocked('This phone holds no registered slot for this poll.');
      return ownSlot;
    case MaskTarget.random:
      if (members.isEmpty) throw PollBlocked('Nobody has verified for this poll yet, so there is no slot to mask.');
      // `nextInt` is uniform, so no registrant gets more cover than another.
      return members[(random ?? Random.secure()).nextInt(members.length)];
  }
}

// ---------------------------------------------------------------------------------------------------------------
// Registration
// ---------------------------------------------------------------------------------------------------------------

/// What a receipt said of a ballot: [VoteOutcome.included] or [VoteOutcome.failed], never pending.
class VoteConfirmation {
  const VoteConfirmation(this.outcome, {this.blockNumber, this.reason});

  final VoteOutcome outcome;
  final int? blockNumber;
  final String? reason;
}

enum RegistrationStep { preparing, waitingForPassport, scanned, provingOnPhone, registering, done, failed }

/// Whether the system's background task of a registration that ended at [end] (`done` or `failed`) ends as done: only a failure ends it as failed.
/// The task already ended as done when the registration transaction was sent and saved (see [RegistrationSession]), so this decides only a
/// registration that ends before that.
bool registrationHoldSucceeded(RegistrationStep end) => end != RegistrationStep.failed;

/// Registers the phone's slot for a poll: a ZKPassport request bound to the phone's Aztec account, then the `register` transaction on Aztec.
///
/// The ZKPassport app opens from the request link and returns to this app; the proof arrives over ZKPassport's encrypted bridge, which
/// replays what was sent while this app was in the background.
///
/// Once the proof arrives it is kept in the keystore, and the proven `register` transaction is kept before it is sent ([PendingAction]):
/// an app that was stopped carries on from there, without a new scan, and never sends a second registration.
class RegistrationSession extends ChangeNotifier {
  RegistrationSession(this._polls, this.poll);

  final AztecPolls _polls;
  final Poll poll;

  RegistrationStep step = RegistrationStep.preparing;
  String detail = 'Starting the Aztec engine';

  /// When the work [detail] names began, while it is one of the engine's start-up parts; `null` otherwise.
  DateTime? detailSince;

  /// The ZKPassport request link (`https://zkpassport.id/r?...`).
  String? url;
  bool bridgeConnected = false;
  String? error;

  /// Where the engine failed, when [error] came from it (see `EngineException.diagnostics`).
  String? errorDetail;
  String? errorReport;
  String? txHash;
  SlotKey? slot;
  final stopwatch = Stopwatch();

  /// When the ZKPassport request was made (unix seconds): the proof is generated after it.
  int? _requestedAt;

  /// The keys of the fresh throwaway account this registration is sent from (`newAccount` of the engine), made before the ZKPassport proof
  /// was asked for because the proof is bound to its address. Kept with the saved proof (a restart resumes with both) and used for nothing
  /// else: the phone's long-lived account only reads, and every other sponsored transaction has an account of its own.
  Map<String, dynamic>? _account;

  /// Carrying on from what the phone saved of an earlier run (a proof or a proven transaction), not starting from a scan.
  bool resumed = false;

  /// Whether the phone holds saved progress of this registration, which "Scan again" throws away.
  bool hasSavedProgress = false;

  /// The saved registration this session works on ([PendingAction.id]).
  String? actionId;

  StreamSubscription<Map<String, dynamic>>? _passportEvents;
  StreamSubscription<EngineProgress>? _progress;
  StreamSubscription<void>? _restarts;
  bool _cancelled = false;
  int _restartsSurvived = 0;

  /// Lets through only the events of the ZKPassport request this session started: the engine holds one request at a time, an event of
  /// another one (a session this one replaced, or that replaced it) is not this session's, and events before `passport.start` answers are held.
  final _passportGate = PassportEventGate();

  /// Held from the start to the moment the registration transaction is sent and saved (or the registration fails or is cancelled first), not
  /// to the end of [run]: [run] returns once the ZKPassport app is open, and the proof and the transaction come later. The wait for the
  /// receipt is not held: the page follows it while the app runs, and a reopened poll resumes the saved registration, which follows it again
  /// (and, if Aztec did not include it, registers again with the saved proof).
  late final _hold = ActionHold(title: 'Registering to vote', stepCount: RegistrationStep.done.index + 1);

  String get _pendingKey => '${poll.e3Id}';

  bool get active => step != RegistrationStep.done && step != RegistrationStep.failed;

  void _set(RegistrationStep next, String text, {DateTime? since}) {
    step = next;
    detail = text;
    detailSince = since;
    if (active) {
      _hold.step(next.index, text);
    } else {
      unawaited(_hold.release(success: registrationHoldSucceeded(next)));
    }
    notifyListeners();
  }

  void _fail(Object cause) {
    if (_cancelled) return;
    debugPrint('[polls] registration failed: $cause');
    error = '$cause';
    errorDetail = cause is EngineException ? cause.diagnostics : null;
    errorReport = cause is EngineException ? cause.report : null;
    _set(RegistrationStep.failed, 'Registration stopped');
  }

  late final int _perfFrom = _polls.engine.perfLog.total;

  /// Where the time went, from the engine's per-command tables since this session began.
  String get perfText => _polls.engine.perfLog.since(_perfFrom).join('\n');

  Future<void> run() async {
    stopwatch.start();
    _perfFrom;
    await _hold.acquire(detail);
    // The voter left while the hold was being taken: nothing is started, and the hold is given back.
    if (_cancelled) {
      await _hold.release(success: false);
      return;
    }
    // The page's ZKPassport request lives in the engine's memory: an engine the system restarted while the voter was away cannot receive the proof.
    _restarts = _polls.engine.restarted.listen((_) {
      if (active && step.index >= RegistrationStep.waitingForPassport.index && step.index <= RegistrationStep.provingOnPhone.index) {
        _fail('The system restarted the Aztec engine while you were in the ZKPassport app, so it cannot receive the proof. Scan again.');
      }
    });
    try {
      for (var attempt = 1;; attempt++) {
        try {
          await _run();
          return;
        } on EngineRestarted catch (restarted) {
          if (attempt >= 3) rethrow;
          _polls.engine.trace('registration: ${restarted.reason}; resuming from the saved step');
        }
      }
    } catch (cause) {
      _fail(cause);
      // `_fail` is silent after a cancel, which still ends the registration.
      await _hold.release(success: false);
    }
  }

  Future<void> _run() async {
    // A retry of the run (the engine restarted) starts with a clean gate: nothing of the earlier request's id or early events carries over.
    _passportGate.reset();
    final scope = poll.scope;
    if (scope == null) throw PollBlocked('The poll has no ZKPassport scope. Pull down to refresh and try again.');
    final status = await _polls.roundStatus(poll);
    if (_cancelled) return;
    if (!status.opened) {
      throw PollBlocked('The round is not open on Aztec yet: the keeper has not relayed it from Ethereum. Try again in a few minutes.');
    }
    // Made before anything is registered with it, so a crash cannot orphan a registration.
    final key = await _polls.secrets.slotKeyOrCreate(poll.e3Id);
    slot = key;
    final saved = await _savedRegistration();
    if (_cancelled) return;
    if (status.isRegistered(key.address)) {
      if (saved == null) throw PollBlocked('This phone is already registered for the poll.');
      // The registration the phone was waiting for is on Aztec.
      await _polls.pending.settle(saved);
      _set(RegistrationStep.done, 'Registered on Aztec');
      return;
    }
    if (saved != null) {
      resumed = true;
      hasSavedProgress = true;
      actionId = saved.id;
    }

    _set(RegistrationStep.preparing, saved != null ? 'Resuming your registration' : 'Preparing your Aztec account and the prover');
    // The board of a network without test documents cannot create such a poll; should one appear anyway, nobody registers for it.
    if (poll.rules.allowMockDocuments && !_polls.config.allowMockDocuments) {
      throw PollBlocked('This poll accepts test documents, which this network does not allow. Do not register for this poll.');
    }
    await _polls.connect(onStep: (s) => _set(RegistrationStep.preparing, s.text, since: s.since));
    // After every await a cancelled session stops: it must not make an account or replace the engine's ZKPassport request, which a newer
    // session may already hold.
    if (_cancelled) return;
    final rules = await _polls.engine.call('checkRules', {
      'nationalityMode': poll.rules.nationalityMode.index,
      'countries': poll.rules.countries,
      'nationalityCommitment': poll.rules.nationalityCommitment,
    });
    if (rules['ok'] != true) throw PollBlocked('${rules['reason']} Do not register for this poll.');
    if (_cancelled) return;
    final requirements = await _polls.engine.call('zkpassportRequirements');
    if (_cancelled) return;
    if (saved != null && await _resume(saved, requirements)) return;
    if (_cancelled) return;

    // The account this registration is sent from, before the proof is asked for (the proof is bound to its address): fresh, so nothing ties
    // it to this phone's other transactions, and the fee ticket the CRISP server issues for the registration names it alone.
    final fresh = await _polls.engine.call('newAccount');
    if (_cancelled) return;
    _account = fresh['keys'] as Map<String, dynamic>;
    final address = fresh['address'] as String;

    await _passportEvents?.cancel();
    if (_cancelled) return;
    _passportEvents = _polls.engine.passport.listen(_onPassport);
    _progress = _polls.engine.progress.listen((p) {
      if (step == RegistrationStep.registering) _set(RegistrationStep.registering, _progressText(p));
    });
    final requestedAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final request = await _polls.engine.call('passport.start', {
      'domain': _polls.config.zkPassportDomain,
      'scope': scope,
      'rules': poll.rules.toPassportJson(),
      'validitySeconds': requirements['validitySeconds'],
      'purpose': 'Check you are eligible to vote in "${poll.title}"',
      'aztecAddress': address,
      'aztecNetwork': _polls.config.aztecNetwork,
      'circuitsVersion': requirements['circuitsVersion'],
      'returnDeepLink': _polls.config.returnLink,
    });
    final requestId = request['requestId'] as String?;
    if (_cancelled) return;
    url = request['url'] as String;
    _requestedAt = requestedAt;
    debugPrint('[polls] ZKPassport request ${request['requestId']}: $url');
    _set(RegistrationStep.waitingForPassport, 'Open the ZKPassport app to scan your document');
    if (_cancelled) return;
    // The events that came before the engine answered, now that their request is known.
    if (requestId == null) throw StateError('The engine started a ZKPassport request without an id.');
    _passportGate.bind(requestId).forEach(_handlePassport);
    await openPassportApp();
  }

  /// What the phone saved of an earlier run of this registration, if anything.
  Future<PendingAction?> _savedRegistration() async {
    final saved = await _polls.pending.store.read(_pendingKey);
    return saved != null && saved.kind == PendingKind.registration ? saved : null;
  }

  /// Continues from what the phone saved: the proven transaction (only followed, or sent again if the node does not have it and it can
  /// still be mined) or the ZKPassport proof (registered with, if the contract would still accept it). Returns false when neither is usable
  /// and the voter has to scan again.
  Future<bool> _resume(PendingAction saved, Map<String, dynamic> requirements) async {
    if (saved.phase == PendingPhase.txProven || saved.phase == PendingPhase.sent) {
      _set(RegistrationStep.registering, 'Resuming: asking the node about your registration transaction');
      if (await _polls.resumeProvenTx(saved) == TxResume.follow) {
        _set(RegistrationStep.registering, 'Resuming: waiting for your registration to be included in a block');
        await _confirm(saved.txHash!);
        return true;
      }
      // It can no longer be mined: the saved proof makes a new one.
      saved
        ..phase = PendingPhase.proved
        ..txHash = null
        ..txExpiresAt = null;
      await _polls.pending.store.write(saved);
    }
    final secret = await _polls.pending.readSecrets(saved);
    final proof = secret?['proof'];
    final account = secret?['account'];
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    // A proof saved without its account (by an earlier version) is bound to the phone's long-lived account, which no longer sends: scan again.
    if (account is Map<String, dynamic>) _account = account;
    if (proof is! Map<String, dynamic> || account is! Map<String, dynamic> || !saved.registrationProofUsable(now, (requirements['validitySeconds'] as num).toInt())) {
      _polls.engine.trace('resume: the saved ZKPassport proof is gone or too old; scanning again');
      await _polls.pending.settle(saved);
      hasSavedProgress = false;
      resumed = false;
      return false;
    }
    _set(RegistrationStep.registering, 'Resuming: registering with the ZKPassport proof saved on this phone');
    await _register(proof, saved);
    return true;
  }

  /// Opens the request in the ZKPassport app, or in the browser when the app cannot take it (see [PassportLauncher]).
  Future<bool> openPassportApp() async {
    final link = url;
    if (link == null) return false;
    return await PassportLauncher(trace: _polls.engine.trace).open(link) != PassportLaunch.failed;
  }

  void _onPassport(Map<String, dynamic> event) => _passportGate.accept(event).forEach(_handlePassport);

  void _handlePassport(Map<String, dynamic> event) {
    if (_cancelled || !active) return;
    switch (event['event']) {
      case 'bridgeConnected':
        bridgeConnected = true;
        notifyListeners();
      case 'requestReceived':
        _set(RegistrationStep.scanned, 'Request opened in the ZKPassport app. Review it and accept.');
      case 'generatingProof':
        _set(RegistrationStep.provingOnPhone, 'The ZKPassport app is generating the proof. This can take a minute.');
      case 'rejected':
        _fail('The request was declined in the ZKPassport app.');
      case 'error':
        _fail(event['message']);
      case 'proof':
        unawaited(_register(event));
    }
  }

  static String _progressText(EngineProgress p) => switch (p.phase) {
        'waiting' => p.detail ?? 'Waiting for an earlier transaction to be sent',
        'preparing' => 'Running the transaction in the Aztec simulator',
        'proving' => 'Proving the transaction with native Barretenberg',
        'sending' => 'Sending the transaction to Aztec and waiting for a block',
        _ => p.detail ?? p.phase,
      };

  /// Keeps the ZKPassport proof (in the keystore) before anything is done with it: it cost the voter a scan.
  Future<PendingAction> _saveProof(Map<String, dynamic> proof) async {
    final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    final action = PendingAction(
      kind: PendingKind.registration,
      key: _pendingKey,
      phase: PendingPhase.proved,
      slot: slot?.address,
      proofRequestedAt: _requestedAt ?? now,
    );
    await _polls.pending.save(
      _pendingKey,
      {
        'proof': {'name': proof['name'], 'proof': proof['proof'], 'vkeyHash': proof['vkeyHash'], 'version': proof['version']},
        // The proof is bound to this account's address: a resumed registration must send from it.
        'account': _account,
      },
      action,
    );
    actionId = action.id;
    hasSavedProgress = true;
    return action;
  }

  /// Registers with [proof]. [saved] is the record the proof was already kept in (a resumed registration); without it the proof is kept first.
  Future<void> _register(Map<String, dynamic> proof, [PendingAction? saved]) async {
    if (step == RegistrationStep.done || (step == RegistrationStep.registering && saved == null)) return;
    _set(RegistrationStep.registering, 'Proof received (${proof['name']}, circuits ${proof['version']}). Registering on Aztec');
    try {
      final owner = saved ?? await _saveProof(proof);
      // The ticket an earlier attempt of this registration was issued (kept with its proof): reused while it lives.
      final held = await _polls.keptTicket(owner);
      final result = await _polls.withTxCheckpoints(
        owner,
        (actionId) => _polls.engine.call(
          'register',
          {
            'actionId': actionId,
            'e3Id': poll.e3Id.toString(),
            'slot': slot!.address,
            'proof': {'proof': proof['proof'], 'vkeyHash': proof['vkeyHash'], 'version': proof['version']},
            'account': _account,
            if (held != null) 'ticket': held.ticket,
          },
          const Duration(minutes: 20),
        ),
        what: 'your registration',
        onWait: (earlier) => _set(RegistrationStep.registering, 'Waiting for $earlier to be sent'),
      );
      txHash = result['txHash'] as String;
      debugPrint('[polls] registered: tx $txHash (${result['timings']}, pxe ${result['pxe']})');
      // The node accepted it (a cast sharing the send mode can return before inclusion): the receipt decides, as it does after a restart.
      await _confirm(txHash!);
    } on EngineRestarted catch (restarted) {
      if (++_restartsSurvived > 3) {
        _fail(restarted);
      } else {
        _polls.engine.trace('registration: ${restarted.reason}; resuming from the saved step');
        unawaited(_resumeAfterRestart());
      }
    } catch (cause) {
      if (cause is EngineException && isTicketSpent(cause.message)) {
        final owner = await _savedRegistration();
        if (owner != null) await _polls.dropTicket(owner);
      }
      _fail(cause);
    } finally {
      await _polls.engine.call('passport.cancel').catchError((Object _) => <String, dynamic>{});
    }
  }

  /// The engine restarted under a running `register`: a new one starts, and the registration continues from the saved proof or transaction.
  Future<void> _resumeAfterRestart() async {
    try {
      resumed = true;
      _set(RegistrationStep.registering, 'The engine restarted. Resuming your registration');
      await _polls.connect();
      final requirements = await _polls.engine.call('zkpassportRequirements');
      final saved = await _savedRegistration();
      if (saved == null || !await _resume(saved, requirements)) throw PollBlocked('The saved ZKPassport proof can no longer be used. Scan again.');
    } on EngineRestarted catch (restarted) {
      if (++_restartsSurvived > 3) {
        _fail(restarted);
      } else {
        unawaited(_resumeAfterRestart());
      }
    } catch (cause) {
      _fail(cause);
    }
  }

  /// Waits for the receipt of a registration transaction the node accepted.
  Future<void> _confirm(String hash) async {
    txHash = hash;
    // The transaction is sent and saved: the background task did its job and ends as done, whatever the receipt says.
    await _hold.release();
    final result = await _polls.awaitReceipt(hash);
    if (result.outcome == VoteOutcome.included) {
      await _registered(hash);
      return;
    }
    // Aztec did not include it: the saved proof (if the contract still accepts it) registers again.
    await _polls.reopenRegistration(_pendingKey, hash);
    _fail('Aztec did not include the registration: ${result.reason}');
  }

  Future<void> _registered(String hash) async {
    await _polls.memory.update(poll.e3Id, (memory) {
      memory
        ..registrationTx = hash
        ..registeredAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;
    });
    await _polls.settleRegistration(_pendingKey, hash);
    hasSavedProgress = false;
    _set(RegistrationStep.done, 'Registered on Aztec');
  }

  Future<void> cancel() async {
    _cancelled = true;
    await _hold.release(success: false);
    await _passportEvents?.cancel();
    await _progress?.cancel();
    await _restarts?.cancel();
    await _polls.engine.call('passport.cancel').catchError((Object _) => <String, dynamic>{});
  }

  @override
  void dispose() {
    _cancelled = true;
    unawaited(_hold.release(success: false));
    unawaited(_passportEvents?.cancel());
    unawaited(_progress?.cancel());
    unawaited(_restarts?.cancel());
    super.dispose();
  }
}

// ---------------------------------------------------------------------------------------------------------------
// Casting
// ---------------------------------------------------------------------------------------------------------------

enum CastStep { check, encrypt, prove, pass, transaction, done }

/// The steps of a vote and of a mask, as the web app lists them.
String castStepLabel(CastStep step, {required bool mask}) => switch (step) {
      CastStep.check => 'Check the round',
      CastStep.encrypt => mask ? 'Encrypt an empty ballot' : 'Encrypt the ballot',
      CastStep.prove => mask ? 'Prove the mask' : 'Prove the ballot',
      CastStep.pass => 'Prove you are registered',
      CastStep.transaction => 'Aztec transaction',
      CastStep.done => 'Sent to Aztec',
    };

/// What the Aztec node says about a cast transaction after it accepted it: the vote is done for the voter when it is accepted, and the
/// inclusion in a block is confirmed in the background.
enum CastConfirmation { pending, included, failed }

/// What Aztec's logs show of an included input: it is the end of its slot's chain (`head`), something was added to the slot after it
/// (`superseded`, for instance a mask), or the logs do not show it yet (`unseen`). Either way it counts only once its epoch is proven.

/// What a cast needs from the checks of the round, for the steps after them.
class _CastContext {
  _CastContext({required this.slot, required this.slotKey, required this.status, required this.credits, required this.wiring});

  final String slot;
  final SlotKey slotKey;
  final AztecRoundStatus status;
  final BigInt credits;
  final ServerWiring wiring;
}

/// Casts one ballot as the poll web app does (`submitBallot`): encrypts it to the poll's committee key, proves it natively, has the CRISP
/// server stage the ciphertext and attest its availability, and sends `cast` to the Aztec contract from this phone's account.
///
/// A vote is a signed one-hot ballot for the phone's own slot. A mask ([maskTarget]) is an unsigned all-zero ballot for any registered slot
/// (the phone's own or another voter's): the circuit adds it to the slot's current ciphertext, so the slot's choice is unchanged, and on Aztec
/// it looks like a vote or a re-vote. Both are staged with the phone's own slot key and spend one staging counter.
///
/// Every step that finishes is saved first ([PendingAction]), so a run the system stopped (the app was closed, the engine's WebView process
/// was taken back) continues from the last saved step: the proofs are not made again, a staging pass is never asked for twice (a spent one moves the ballot to the next counter), the proven
/// transaction is sent again only if the node does not have it, and a transaction the node accepted is only followed.
class CastSession extends ChangeNotifier {
  CastSession(this._polls, this.poll, {this.option, this.maskTarget, this.resuming = false})
      : assert((option == null) != (maskTarget == null), 'a vote or a mask, not both');

  final AztecPolls _polls;
  final Poll poll;

  /// The option voted for; `null` for a mask.
  final int? option;

  /// Whose slot is masked; `null` for a vote.
  final MaskTarget? maskTarget;

  bool get isMask => maskTarget != null;

  /// Carrying on from the progress the phone saved of an earlier run (shown as "Resuming…"): the app was closed, or the system stopped it.
  bool resuming;

  /// The steps whose results were restored from the saved progress instead of made again in this run.
  final restored = <CastStep>{};

  /// Whether the phone holds saved progress of this ballot, which "Start over" throws away.
  bool hasSavedProgress = false;

  /// The saved action this session works on ([PendingAction.id]): what a checkpoint, a receipt or "Start over" of this session applies to.
  String? actionId;

  /// The slot the mask is for, once it is drawn.
  String? maskedSlot;

  CastStep step = CastStep.check;
  String detail = 'Starting';

  /// When the work [detail] names began, while it is one of the engine's start-up parts; `null` otherwise.
  DateTime? detailSince;
  String? error;
  String? errorDetail;
  String? errorReport;
  String? txHash;

  /// The inclusion of [txHash] in a block, confirmed after the node accepted it. `failed` also sets [error] and undoes the vote in memory.
  CastConfirmation confirmation = CastConfirmation.pending;
  int? blockNumber;

  /// Whether Aztec shows the included input as the end of its slot's chain; `null` until a receipt said included.
  HeadStatus? headStatus;

  /// The parent the sent ballot named and the hash of its ciphertext: what tells a lost race (the head moved) and the slot head apart.
  int? _sentParent;
  int? _sentLastSeen;
  String? _sentHash;

  /// The slot the sent ballot wrote (`action.slot`): a mask resumed from a saved record is for the slot the record names, which `_run` has
  /// not drawn again.
  String? _sentSlot;

  /// How many times this session made the ballot again because another input landed on the slot first.
  int _lostRaces = 0;
  bool _disposed = false;
  final stopwatch = Stopwatch();

  /// When each step began, on [stopwatch].
  final startedAt = <CastStep, Duration>{};

  /// Wall time of the steps that ended, in milliseconds.
  final timings = <String, int>{};

  bool get active => error == null && step != CastStep.done;

  void _enter(CastStep next, String text, {DateTime? since}) {
    step = next;
    detail = text;
    detailSince = since;
    startedAt.putIfAbsent(next, () => stopwatch.elapsed);
    _hold.step(next.index, text);
    debugPrint('[polls] cast ${next.name}: $text (${stopwatch.elapsed.inSeconds}s)');
    notifyListeners();
  }

  late final int _perfFrom = _polls.engine.perfLog.total;

  /// Where the time went, from the engine's per-command tables since this session began.
  String get perfText => _polls.engine.perfLog.since(_perfFrom).join('\n');

  /// The seconds each step took, as the panel shows them.
  String get stepsText {
    final begun = CastStep.values.where(startedAt.containsKey).toList();
    return [
      for (var i = 0; i < begun.length; i++)
        '${castStepLabel(begun[i], mask: isMask)}: ${(((i + 1 < begun.length ? startedAt[begun[i + 1]]! : stopwatch.elapsed) - startedAt[begun[i]]!).inMilliseconds / 1000).toStringAsFixed(1)} s',
      if (restored.isNotEmpty) 'restored from saved progress: ${restored.map((s) => castStepLabel(s, mask: isMask)).join(', ')}',
      ...timings.entries.map((e) => '  ${e.key}: ${(e.value / 1000).toStringAsFixed(1)} s'),
    ].join('\n');
  }

  /// Held from the start of the vote to the moment its transaction is sent and saved (or it fails, or the panel closes first): the screen
  /// stays on, and the platform is asked to keep the app running in the background and shows the steps (see [ActionHold]). The wait for
  /// the receipt is not held: the heavy work is done, and [_watch] follows it while the app runs. If the system stops the app first, the
  /// saved `sent` action is resumed as a session when the poll is opened again ([AztecPolls.resumeCast]), and that session does what
  /// [_watch] does: a ballot that lost the race for its slot is made again (it takes the hold again for that attempt), and any other
  /// failure is shown.
  late final _hold = ActionHold(title: isMask ? 'Adding a mask' : 'Casting your vote', stepCount: CastStep.values.length);

  String get _pendingKey => '${poll.e3Id}';

  Future<void> run() async {
    stopwatch.start();
    _perfFrom;
    await _hold.acquire(detail);
    await _runGuarded();
  }

  /// The run itself, from the checks to the node's acceptance; again, from scratch, when the ballot lost the race for its slot.
  Future<void> _runGuarded() async {
    stopwatch.start();
    final progress = _polls.engine.progress.listen((p) {
      if (step == CastStep.transaction) _enter(CastStep.transaction, RegistrationSession._progressText(p));
    });
    try {
      for (var attempt = 1;; attempt++) {
        try {
          await _polls.afterEarlierBallot(
            _pendingKey,
            _run,
            onWait: () => _enter(step, 'Waiting for your earlier ${isMask ? 'mask' : 'ballot'} on this poll to finish'),
          );
          break;
        } on EngineRestarted catch (restarted) {
          // The system took the engine's WebView back: a new engine starts and the run continues from its last saved step.
          if (attempt >= 3) rethrow;
          resuming = true;
          _polls.engine.trace('${isMask ? 'mask' : 'vote'}: ${restarted.reason}; resuming from the saved step (attempt ${attempt + 1})');
          _enter(step, 'The engine was restarted. Resuming from your saved progress');
        }
      }
    } catch (cause) {
      debugPrint('[polls] cast failed: $cause');
      error = '$cause';
      errorDetail = cause is EngineException ? cause.diagnostics : null;
      errorReport = cause is EngineException ? cause.report : null;
      await _hold.release(success: false);
      notifyListeners();
    } finally {
      stopwatch.stop();
      await progress.cancel();
    }
  }

  /// Runs `body` and keeps how long it took under `name`, in [timings]: the check of the round is one step on screen and several calls here.
  Future<T> _timed<T>(String name, Future<T> Function() body) async {
    final watch = Stopwatch()..start();
    try {
      return await body();
    } finally {
      timings[name] = watch.elapsedMilliseconds;
    }
  }

  static BigInt _field(String hexField) => BigInt.parse(hexField.startsWith('0x') ? hexField.substring(2) : hexField, radix: 16);

  static int get _now => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  /// The unfinished action the phone saved for the poll, when it is this ballot: the same kind, the same option (a mask: the same slot when
  /// it is for this phone's own). A different one is thrown away, unless its transaction may already be with the node: a new ballot must not
  /// start over it.
  Future<PendingAction?> _savedAction(String ownSlot) async {
    final saved = await _polls.pending.store.read(_pendingKey);
    if (saved == null || !saved.isCast) return null;
    var same = saved.kind == (isMask ? PendingKind.mask : PendingKind.vote);
    if (same && !isMask) same = (await _polls.pending.readSecrets(saved))?['option'] == option;
    if (same && isMask && maskTarget == MaskTarget.self) same = saved.slot == ownSlot;
    if (same) return saved;
    if (saved.phase.index >= PendingPhase.txProven.index) {
      throw PollBlocked('An earlier ${saved.kind.name} of this phone is still being sent to Aztec. It finishes first.');
    }
    await _polls.pending.settle(saved);
    return null;
  }

  Future<void> _run() async {
    final e3Id = poll.e3Id;
    final polls = _polls;
    _enter(CastStep.check, resuming ? 'Resuming from your saved progress' : 'Reading the round from Ethereum, Aztec and the CRISP server');
    final paramSetRefusal = polls.config.paramSetRefusal(poll.paramSet);
    if (paramSetRefusal != null) throw PollBlocked(paramSetRefusal);
    final slotKey = await polls.secrets.slotKey(e3Id);
    if (slotKey == null) throw PollBlocked('This phone does not hold the key of a slot registered for this poll, so it cannot ${isMask ? 'add a mask' : 'sign a ballot'}.');

    var saved = await _savedAction(slotKey.address);
    CastSecrets? secrets;
    if (saved != null) {
      final stored = await polls.pending.readSecrets(saved);
      secrets = stored == null ? null : CastSecrets.fromJson(stored);
      // The proofs are needed to go on unless the node already has the transaction.
      if (secrets == null && saved.phase.index < PendingPhase.sent.index) {
        polls.engine.trace('resume: the saved proofs are gone from the keystore; starting this ballot over');
        await polls.pending.settle(saved);
        saved = null;
      }
    }
    if (saved != null) {
      resuming = true;
      hasSavedProgress = true;
      actionId = saved.id;
      _markRestored(saved);
      polls.engine.trace('resume: ${isMask ? 'mask' : 'vote'} at ${saved.phase.name}${saved.stagingCounter == null ? '' : ', staging pass #${saved.stagingCounter}'}');
    }

    // The node already has the transaction: only its receipt is awaited.
    if (saved != null && saved.phase == PendingPhase.sent) {
      await _recordSent(saved, saved.txHash!);
      return;
    }
    // A proven transaction was saved: the node's receipt decides whether it is followed, sent again, or proven again.
    if (saved != null && saved.phase == PendingPhase.txProven) {
      _enter(CastStep.transaction, 'Resuming: asking the node whether it has your transaction');
      if (await polls.resumeProvenTx(saved) == TxResume.follow) {
        await _recordSent(saved, saved.txHash!);
        return;
      }
      saved
        ..phase = PendingPhase.staged
        ..txHash = null
        ..txExpiresAt = null;
      await polls.pending.store.write(saved);
    }

    final status = await _timed('round logs from Aztec', () => polls.roundStatus(poll));
    if (!status.opened) throw PollBlocked('The round is not open on Aztec yet.');
    final committee = status.committeeKey;
    if (!status.keyPublished || committee == null) throw PollBlocked('The committee key has not reached Aztec yet.');
    if (BigInt.parse(committee) != BigInt.parse(poll.committeeKeyCommitment)) {
      throw PollBlocked('The committee key on Aztec is not the one Interfold published for this poll.');
    }
    if (!status.isRegistered(slotKey.address)) throw PollBlocked("This phone's slot is not registered for this poll yet.");
    // The slot written: the phone's own for a vote, the masked registrant's for a mask (the one the saved mask was for, when resuming).
    final slot = saved?.slot ?? (isMask ? maskSlot(maskTarget!, ownSlot: slotKey.address, members: status.members) : slotKey.address);
    maskedSlot = isMask ? slot : null;
    final wiring = await _timed('server wiring', () => polls.serverWiring());
    final memory = await polls.memory.read(e3Id);
    // A ballot that spent a pass already is not counted again.
    if ((saved == null || saved.phase.index <= PendingPhase.proved.index) && await polls.stagingUsed(e3Id) >= wiring.stagingMaxRequests) {
      throw PollBlocked('This slot has used all ${wiring.stagingMaxRequests} ballots and masks the CRISP server accepts from one voter in a poll.');
    }

    await _timed('engine connect', () => polls.connect(onStep: (s) => _enter(CastStep.check, s.text, since: s.since)));
    final onChain = await _timed('round and slot on Aztec', () => polls.engine.call('roundOnChain', {'e3Id': e3Id.toString(), 'slot': slot}, const Duration(minutes: 3)));
    final round = onChain['round'] as Map<String, dynamic>?;
    if (round == null) throw PollBlocked('The round is not open on Aztec yet.');
    if (onChain['slotRegistered'] != true) throw PollBlocked(isMask ? 'That slot is not registered for this poll.' : "This phone's slot is not registered for this poll yet.");
    final credits = BigInt.parse(round['credits'].toString());
    final context = _CastContext(slot: slot, slotKey: slotKey, status: status, credits: credits, wiring: wiring);

    // Proofs made against another census (someone registered since) no longer fit the contract's: this ballot starts over.
    if (saved != null && secrets != null) {
      final root = secrets.proofs.censusRoot;
      if (root == null || _field(root) != BigInt.parse(status.censusRoot)) {
        polls.engine.trace('resume: the census changed since the proofs were made; starting this ballot over');
        await polls.pending.settle(saved);
        saved = null;
        secrets = null;
        restored.clear();
      }
    }

    // Someone else may have written to the slot since the proofs were made (a mask from another phone moves its head without changing the
    // census): the ballot names the head it was made against, so a moved head starts it over. Only before the transaction was proven: from
    // then on the transaction-first recovery above decides.
    if (saved != null && secrets != null && saved.phase.index < PendingPhase.txProven.index) {
      // Any input that landed on the slot since moves its latest entry: the ballot, whose parent and guard were read before, starts over.
      final entries = await polls.slotEntries(e3Id, slot);
      if (lastSeenOf(entries) != saved.lastSeenPlusOne) {
        polls.engine.trace('resume: the slot has a newer ballot since the proofs were made; starting this ballot over');
        await polls.pending.settle(saved);
        saved = null;
        secrets = null;
        restored.clear();
      }
    }

    BallotProofs proofs;
    PendingAction action;
    if (saved == null || secrets == null) {
      (action, proofs) = await _encryptAndProve(context, memory);
    } else {
      action = saved;
      proofs = secrets.proofs;
    }
    actionId = action.id;

    while (action.phase != PendingPhase.sent) {
      switch (action.castResume(_now)) {
        case CastResume.stage:
        case CastResume.restage:
          await _stage(action, context);
        case CastResume.cast:
          await _sendCast(action, context, proofs);
        case CastResume.fresh:
        case CastResume.sendProven:
        case CastResume.confirm:
          throw StateError('The saved ballot is in an unexpected state (${action.phase.name}).');
      }
    }
  }

  /// The steps a saved ballot has behind it are shown as done.
  void _markRestored(PendingAction saved) {
    if (saved.phase.index >= PendingPhase.proved.index) restored.addAll([CastStep.check, CastStep.encrypt, CastStep.prove]);
    if (saved.phase.index >= PendingPhase.staged.index) restored.add(CastStep.pass);
    if (saved.phase.index >= PendingPhase.txProven.index) restored.add(CastStep.transaction);
  }

  /// Encrypts the ballot, proves it, and saves the proofs (in the keystore) and the ballot's public parts before anything is staged.
  Future<(PendingAction, BallotProofs)> _encryptAndProve(_CastContext context, PollMemory memory) async {
    final e3Id = poll.e3Id;
    final polls = _polls;
    final slot = context.slot;
    final status = context.status;

    // The committee key from the server, accepted only if it matches the on-chain commitment: encrypting to another key would let its
    // supplier read the ballot.
    final publicKey = await _timed('committee key from the server', () => polls.server.committeeKey(e3Id));
    if (publicKey == null) throw PollBlocked('The server has no committee key for this round yet.');
    final preset = BfvParamSets.presetOf(poll.paramSet);
    if (preset == null) throw PollBlocked(BfvParamSets.refusal(poll.paramSet)!);
    final commitment = await _timed('committee key commitment', () => committeeKeyCommitment(preset: preset, publicKey: publicKey));
    if (BigInt.parse(commitment) != BigInt.parse(poll.committeeKeyCommitment)) {
      throw PollBlocked("The committee key the server returned does not match the poll's on-chain commitment. Not voting.");
    }

    // The head of the slot: the end of its chain of usable entries (their bytes re-commit to the logged commitment, as the tally judges them).
    // A new input has to name it as its parent or the tally drops it, so a head that cannot be resolved is an error, never an empty slot.
    final SlotState slotState;
    try {
      slotState = await _timed('slot head', () => polls.slotState(poll, slot, preset, memory: memory));
    } on SlotHeadUnavailable catch (unavailable) {
      throw PollBlocked(unavailable.message);
    }
    final head = slotState.head;
    final lastSeenPlusOne = slotState.lastSeenPlusOne;

    // ------------------------------------------------------------------------------------------------------
    _enter(CastStep.encrypt, isMask ? 'Encrypting an empty ballot to the committee key' : 'Encrypting your ballot to the committee key');
    final watch = Stopwatch()..start();
    final vote = Uint64List(poll.numOptions);
    if (!isMask) vote[option!] = BigInt.one;
    final prepared = await prepareBallot(
      req: BallotRequest(
        preset: preset,
        census: Census.merkle,
        publicKey: publicKey,
        slotAddress: slot,
        vote: vote,
        isMaskVote: isMask,
        numOptions: poll.numOptions,
        previousCiphertext: head?.ciphertext,
        previousIndex: head == null ? null : BigInt.from(head.index),
        balance: context.credits.toString(),
        merkleLeaves: status.censusLeaves,
      ),
    );
    final censusRoot = BigInt.parse(status.censusRoot);
    if (BigInt.parse((jsonDecode(prepared.inputsJson) as Map<String, dynamic>)['merkle_root'] as String) != censusRoot) {
      throw PollBlocked('The census rebuilt from the Aztec logs does not match the ballot inputs. Not voting.');
    }
    timings['encrypt'] = watch.elapsedMilliseconds;

    // ------------------------------------------------------------------------------------------------------
    _enter(CastStep.prove, isMask ? 'Proving the mask on your phone' : 'Signing and proving the ballot on your phone');
    watch.reset();
    final digest = await ballotDigest(
      chainId: BigInt.from(polls.config.chainId),
      program: poll.program,
      e3Id: e3Id.toString(),
      slot: slot,
      ctCommitment: prepared.ctCommitment,
    );
    // A mask carries the placeholder signature of the SDK, not a signature of the slot's key.
    final signature = isMask ? await maskSignature() : await signBallot(privateKey: context.slotKey.privateKey, digestHex: digest);
    final inputs = await attachSignature(preparedInputsJson: prepared.inputsJson, digestHex: digest, signatureHex: signature);
    await Srs.ensure();
    final proven = await proveBase(preset: preset, census: Census.merkle, inputsJson: inputs);
    timings['prove_ballot'] = watch.elapsedMilliseconds;
    timings['prove_encryption_native'] = proven.timings.proveEncryptionMs.toInt();
    timings['prove_ballot_native'] = proven.timings.proveBallotMs.toInt();
    // The values the contract will check, so a mistake fails here and not in a rejected transaction.
    final pi = [for (final value in proven.ballot.publicInputs) _field(value)];
    if (pi.length != 10) throw StateError('The ballot proof has ${pi.length} public inputs, expected 10.');
    if (proven.encryption.publicInputs.length != 3) throw StateError('The encryption proof has an unexpected number of public inputs.');
    for (final proof in [proven.encryption, proven.ballot]) {
      // The sizes `cast` takes: a 115-field verification key and a 410-field proof of a `noir-recursive-no-zk` circuit.
      if (proof.vkFields.length != 115 || proof.proofFields.length != 410) {
        throw StateError('A ballot proof has ${proof.vkFields.length} key fields and ${proof.proofFields.length} proof fields, expected 115 and 410.');
      }
    }
    // One pair of verification keys per deployment, fixed by the BFV preset it was deployed for: `cast` rejects any other. Found here, with the
    // proofs just made, it costs no staging pass and no transaction.
    final deployed = await _timed('deployed verification keys', () => polls.engine.call('baseVkHashes'));
    if (_field(deployed['encryption'] as String) != _field(proven.encryption.vkHash) || _field(deployed['crisp'] as String) != _field(proven.ballot.vkHash)) {
      throw PollBlocked("The circuits for this poll's parameter set are not the ones its Aztec contract was deployed for, so the contract would reject the ballot. Nothing was staged or sent.");
    }
    if (pi[4] != censusRoot) throw StateError('The proof was made against a different census root than the one rebuilt from the logs.');
    if (pi[7] != _field(prepared.ctCommitment)) throw StateError('The proof commits to a different ciphertext than the one prepared.');

    final proofs = BallotProofs(
      encryption: ProofFields(vk: proven.encryption.vkFields, proof: proven.encryption.proofFields, publicInputs: proven.encryption.publicInputs),
      ballot: ProofFields(vk: proven.ballot.vkFields, proof: proven.ballot.proofFields, publicInputs: proven.ballot.publicInputs),
    );
    // The proofs and the option are kept in the keystore, then the record that says they exist: a stop in between leaves nothing to resume from.
    final action = PendingAction(
      kind: isMask ? PendingKind.mask : PendingKind.vote,
      key: _pendingKey,
      phase: PendingPhase.proved,
      slot: slot,
      ciphertext: '0x${toHex(prepared.encryptedVote)}',
      ctCommitment: prepared.ctCommitment,
      parentIndexPlusOne: prepared.parentIndexPlusOne.toInt(),
      lastSeenPlusOne: lastSeenPlusOne,
    );
    await polls.pending.save(_pendingKey, CastSecrets(option: option, proofs: proofs).toJson(), action);
    hasSavedProgress = true;
    return (action, proofs);
  }

  /// Takes the staging pass and has the server attest the ciphertext. The server refuses any second use of a pass tag, so a pass is never
  /// asked for twice:
  /// - a counter saved without an attestation (the stop came between the request and the saved answer) is tried once; if the server says it
  ///   was already used, that pass is spent and the ballot takes the next counter;
  /// - an attestation that expired belongs to a spent pass: the ballot takes the next counter and stages again.
  /// Every spent pass is recorded in the ballot's [PendingAction.spentPasses] (no ballot was cast with it), and the counter in use is written
  /// down before the request.
  Future<void> _stage(PendingAction action, _CastContext context) async {
    final e3Id = poll.e3Id;
    final polls = _polls;
    final maxRequests = context.wiring.stagingMaxRequests;
    final used = await polls.stagingUsed(e3Id);
    if (action.stagingCounter == null) {
      action.beginStaging(used);
    } else if (action.phase == PendingPhase.staged) {
      polls.engine.trace('resume: the attestation of pass #${action.stagingCounter} expired; that pass is spent, taking the next');
      action.abandonPass(nextStagingCounter(action.stagingCounter!, used));
    }
    while (true) {
      final counter = action.stagingCounter!;
      if (counter >= maxRequests) {
        await polls.pending.store.write(action);
        throw PollBlocked('This slot has used all $maxRequests ballots and masks the CRISP server accepts from one voter in a poll.');
      }
      _enter(CastStep.pass, 'Proving you hold a registered slot, without saying which${action.spentPasses.isEmpty ? '' : ' (pass #$counter)'}');
      await polls.pending.store.write(action);
      // The counter is consumed before staging: a refused or lost staging used its pass.
      await polls.takeStagingPass(e3Id, counter);
      final Map<String, dynamic> staged;
      try {
        staged = await polls.engine.call(
          'stage',
          {
            'serverUrl': polls.config.serverUrl,
            'l1ChainId': polls.config.chainId,
            'program': poll.program,
            'e3Id': e3Id.toString(),
            'slot': context.slot,
            'ciphertext': action.ciphertext,
            'ciphertextCommitment': action.ctCommitment,
            'parentIndexPlusOne': action.parentIndexPlusOne,
            'census': {'root': context.status.censusRoot, 'leaves': context.status.censusLeaves},
            'credits': context.credits.toString(),
            'maxRequests': maxRequests,
            'counter': counter,
            'slotKey': context.slotKey.privateKeyHex,
            'availabilitySigner': context.wiring.signer,
          },
          const Duration(minutes: 10),
        );
      } on EngineException catch (refused) {
        if (!isTagUsed(refused.message)) rethrow;
        // The server has this pass already (a request of an earlier run reached it): spent, not an error.
        polls.engine.trace('staging: the server already has pass #$counter; it is spent, taking the next');
        action.abandonPass(nextStagingCounter(counter, await polls.stagingUsed(e3Id)));
        continue;
      }
      debugPrint('[polls] staging ${staged['timings']}');
      timings['staging_pass'] = (staged['timings'] as Map<String, dynamic>)['staging_pass'] as int;
      timings['stage_input'] = (staged['timings'] as Map<String, dynamic>)['stage_input'] as int;
      action.stagedWith(staged['attestation'] as Map<String, dynamic>);
      await polls.pending.store.write(action);
      return;
    }
  }

  /// Proves the Aztec transaction from the saved proofs and attestation and sends it. The worker hands the proven transaction over before it
  /// sends it ([AztecPolls.withTxCheckpoints]), so its hash is saved when the node first sees it.
  Future<void> _sendCast(PendingAction action, _CastContext context, BallotProofs proofs) async {
    final polls = _polls;
    _enter(CastStep.transaction, 'Running the transaction in the Aztec simulator');
    final watch = Stopwatch()..start();
    final attestation = action.attestation!;
    // The ticket (and the account it is for) an earlier attempt of this action was issued: the cast's account is per attempt, so a resumed
    // attempt sends from the same one, with the same ticket, while it lives.
    final held = await polls.keptTicket(action);
    final Map<String, dynamic> result;
    try {
      result = await polls.withTxCheckpoints(
        action,
        (actionId) => polls.engine.call(
          'cast',
          {
            if (held != null) 'ticket': held.ticket,
            if (held != null) 'castAccount': held.account,
            'actionId': actionId,
            'e3Id': poll.e3Id.toString(),
            'encryptionVk': proofs.encryption.vk,
            'encryptionProof': proofs.encryption.proof,
            'encryptionPublicInputs': proofs.encryption.publicInputs,
            'crispVk': proofs.ballot.vk,
            'crispProof': proofs.ballot.proof,
            'slot': context.slot,
            'ctCommitment': action.ctCommitment,
            'encryptedVoteHash': attestation['encryptedVoteHash'],
            'parentIndexPlusOne': action.parentIndexPlusOne,
            'lastSeenPlusOne': action.lastSeenPlusOne,
            'prevCommitment': _field(proofs.ballot.publicInputs[0]).toString(),
            'censusRoot': context.status.censusRoot,
            'attestation': attestation,
            'encryptedVote': action.ciphertext,
            'stagingCounter': action.stagingCounter,
          },
          const Duration(minutes: 30),
        ),
        what: isMask ? 'your mask' : 'your ballot',
        onWait: (earlier) => _enter(CastStep.transaction, 'Waiting for $earlier to be sent'),
      );
    } on EngineException catch (refused) {
      if (isTicketSpent(refused.message)) await polls.dropTicket(action);
      rethrow;
    }
    timings['transaction'] = watch.elapsedMilliseconds;
    if (result['checkpointed'] != true) polls.engine.trace('WARNING the proven transaction was sent without being saved first; a stop now cannot be resumed safely');
    debugPrint('[polls] cast tx ${result['txHash']} (${result['timings']}, pxe ${result['pxe']})');
    await _recordSent(action, result['txHash'] as String);
  }

  /// The node accepted [hash]: the ballot is recorded in the phone's memory (once, whoever got here first), the saved action moves to
  /// "sent" and its receipt is followed. The proofs and the option stay in the keystore until a receipt settles it.
  Future<void> _recordSent(PendingAction action, String hash) async {
    final polls = _polls;
    final slot = action.slot!;
    final ciphertext = action.ciphertext;
    final encryptedVoteHash = action.attestation?['encryptedVoteHash'] as String?;
    txHash = hash;
    _sentParent = action.parentIndexPlusOne;
    _sentLastSeen = action.lastSeenPlusOne;
    _sentSlot = slot;
    _sentHash = encryptedVoteHash?.toLowerCase();
    // From here the slot's head is this ciphertext, whatever happens next.
    await polls.memory.update(poll.e3Id, (m) {
      if (m.hasBallot(hash)) return;
      if (ciphertext != null && encryptedVoteHash != null) m.ciphertexts[encryptedVoteHash.toLowerCase()] = ciphertext.substring(2);
      final at = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      // A mask is kept apart from the votes: it never changes the phone's current vote.
      if (isMask) {
        m.recordMask(hash, at, slot);
      } else {
        m.recordVote(hash, at, option!);
      }
    });
    action.sentTx(hash);
    // Only a record that is still this action's: a receipt that settled it meanwhile has removed it, and it is not written again.
    await polls.pending.store.markSent(action, hash);
    startedAt.putIfAbsent(CastStep.done, () => stopwatch.elapsed);
    step = CastStep.done;
    detail = isMask ? 'The Aztec node accepted your mask' : 'The Aztec node accepted your ballot';
    // Sent and saved: the background task did its job and ends as done, whatever the receipt says.
    await _hold.release();
    notifyListeners();
    unawaited(_watch(hash));
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_hold.release());
    super.dispose();
  }

  Future<(String, List<SlotEntry>)?> _slotEntries() async {
    final slot = _sentSlot ?? maskedSlot ?? (await _polls.secrets.slotKey(poll.e3Id))?.address;
    if (slot == null) return null;
    return (slot, await _polls.slotEntries(poll.e3Id, slot));
  }

  /// Whether another input landed on the slot since the failed ballot was made: its latest entry (the guard `cast` carries) is no longer the
  /// one the ballot saw. A failed read says nothing, so it is "no".
  Future<bool> _headMoved() async {
    try {
      // A session resumed after the app was stopped has not connected the engine yet: the slot head is read through the wallet's node.
      await _polls.connect();
      final slotEntries = await _slotEntries();
      return slotEntries != null && lastSeenOf(slotEntries.$2) != _sentLastSeen;
    } catch (cause) {
      debugPrint('[polls] could not read the slot head: $cause');
      return false;
    }
  }

  /// Where the included input stands in its slot's chain, from Aztec's logs.
  Future<HeadStatus> _headStatusOf() async {
    for (var attempt = 1; attempt <= 3; attempt++) {
      try {
        final slotEntries = await _slotEntries();
        final sentHash = _sentHash;
        final sentParent = _sentParent;
        if (slotEntries != null && sentHash != null && sentParent != null) {
          final (slot, entries) = slotEntries;
          if (selectionOf(entries, null, encryptedVoteHash: sentHash, parentIndexPlusOne: sentParent) != HeadStatus.unseen) {
            // Judged the way the tally judges it. A head that cannot be resolved yet (bytes nowhere) leaves it "unseen": confirmed once proven.
            final preset = BfvParamSets.presetOf(poll.paramSet);
            if (preset != null) {
              final state = await _polls.slotState(poll, slot, preset);
              return selectionOf(entries, state.head?.index, encryptedVoteHash: sentHash, parentIndexPlusOne: sentParent);
            }
          }
        }
      } catch (cause) {
        debugPrint('[polls] could not confirm the slot head: $cause');
      }
      if (attempt < 3) await Future<void>.delayed(const Duration(seconds: 4));
    }
    return HeadStatus.unseen;
  }

  /// What the panel says of the input's place on Aztec once it is included.
  String get headNote => switch (headStatus) {
        HeadStatus.head => "Aztec shows it as the slot's latest input; confirmed once proven.",
        HeadStatus.superseded => 'Another input (for example a mask) was added to the slot after it; confirmed once proven.',
        HeadStatus.dropped => "Aztec has it, but it does not extend the slot's latest ballot, so the tally will not count it. Vote again.",
        HeadStatus.unseen => 'Aztec has not shown it in its logs yet; confirmed once proven.',
        null => 'Confirmed once proven.',
      };

  /// The session starts over for the next attempt after a lost race: nothing of the failed one is shown.
  void _resetForLostRace() {
    step = CastStep.check;
    detail = 'Another input landed on the slot first: reading its head again (attempt ${_lostRaces + 1})';
    error = null;
    errorDetail = null;
    errorReport = null;
    txHash = null;
    confirmation = CastConfirmation.pending;
    blockNumber = null;
    headStatus = null;
    resuming = false;
    restored.clear();
    startedAt.clear();
    hasSavedProgress = false;
    actionId = null;
    _hold.step(CastStep.check.index, detail);
    if (!_disposed) notifyListeners();
  }

  /// Follows the ballot until a receipt settles it (see [AztecPolls.confirmBallot]). One that failed is already out of the phone's memory
  /// (as the current vote, or as the last mask); the voter is told to send it again.
  Future<void> _watch(String hash) async {
    final watch = Stopwatch()..start();
    final VoteConfirmation result;
    try {
      result = await _polls.confirmBallot(poll.e3Id, hash);
    } catch (cause) {
      // The receipt could not be written down on this phone (see [AztecPolls.confirmBallot]). Not a failed transaction: it may well be
      // included, and the poll page follows it again the next time it opens.
      debugPrint('[polls] cast tx $hash: could not record its receipt: $cause');
      error = 'Your ${isMask ? 'mask' : 'ballot'} was sent to Aztec, but this phone could not save what happened to it ($cause). It is not lost: open the poll again to check it.';
      if (!_disposed) notifyListeners();
      return;
    }
    timings['confirm'] = watch.elapsedMilliseconds;
    var giveUp = false;
    if (result.outcome == VoteOutcome.failed && !_disposed) {
      // Another input landed on the slot between reading its head and the transaction: the contract refuses an input whose parent is not the
      // head. The ballot is made again against the new head (its failed record is already out of the phone's memory), a few times.
      final lost = isLostRace(result.reason, headMoved: await _headMoved());
      // The voter may have left the page while the head was read: no new ballot is started for a session nobody follows. The failed
      // ballot's receipt is recorded either way (`confirmBallot`).
      if (lost && !_disposed) {
        if (_lostRaces + 1 < lostRaceAttempts) {
          _lostRaces++;
          _polls.engine.trace('cast tx $hash lost the race for its slot (${result.reason}); making the ballot again (attempt ${_lostRaces + 1})');
          await _hold.acquire('Another input landed on the slot first: making your ballot again');
          if (_disposed) {
            // The voter left while the hold was taken: nothing is started, and the hold is given back.
            await _hold.release();
            return;
          }
          _resetForLostRace();
          await _runGuarded();
          return;
        }
        giveUp = true;
      }
    }
    if (result.outcome == VoteOutcome.included) {
      confirmation = CastConfirmation.included;
      blockNumber = result.blockNumber;
      if (!_disposed) notifyListeners();
      headStatus = await _headStatusOf();
    } else {
      confirmation = CastConfirmation.failed;
      error = giveUp
          ? lostRaceGiveUp
          : isMask
              ? 'Aztec did not include your mask: ${result.reason}. Nothing else changed. Add it again.'
              : 'Aztec did not include your ballot: ${result.reason}. Your vote was not counted. Vote again.';
    }
    debugPrint('[polls] cast tx $hash ${confirmation.name} in ${watch.elapsedMilliseconds} ms');
    if (!_disposed) notifyListeners();
  }
}
