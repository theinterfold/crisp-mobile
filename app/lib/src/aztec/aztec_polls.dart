import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'package:flutter/foundation.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart' show Uint64List;
import 'package:http/http.dart' as http;
import 'package:url_launcher/url_launcher.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

import '../crisp_server.dart';
import '../hex.dart';
import '../rust/api/crisp.dart';
import '../srs.dart';
import 'aztec_config.dart';
import 'aztec_store.dart';
import 'engine.dart';
import 'poll_models.dart';

/// Keeps the screen on from [acquire] to [release]. A phone that locks its screen suspends the app and, with it, the prover and the engine's
/// WebView; a vote takes minutes and the screen's auto-lock is 30 s on many phones. Holds count, so two sessions never switch it off for each other.
class ScreenHold {
  static int _holds = 0;
  bool _mine = false;

  Future<void> acquire() async {
    if (_mine) return;
    _mine = true;
    if (_holds++ > 0) return;
    try {
      await WakelockPlus.enable();
    } catch (error) {
      debugPrint('[polls] could not keep the screen on: $error');
    }
  }

  Future<void> release() async {
    if (!_mine) return;
    _mine = false;
    if (--_holds > 0) return;
    try {
      await WakelockPlus.disable();
    } catch (_) {}
  }
}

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
  AztecPolls({required this.config, required this.engine, AztecSecrets? secrets, PollMemoryStore? memory, http.Client? client})
      : secrets = secrets ?? AztecSecrets(),
        memory = memory ?? PollMemoryStore(),
        server = CrispServer(config.serverUrl, client: client),
        _http = client ?? http.Client() {
    engine.onStopped = _forgetEngine;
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
    await engine.call('init', {'nodeUrl': config.aztecNodeUrl, 'aztecContract': deployment.aztecContract, 'interfold': deployment.interfold});
    _workerReady = true;
  }

  /// What Aztec's public logs say about a poll's round. No wallet is needed.
  Future<AztecRoundStatus> roundStatus(Poll poll) async {
    await _initWorker();
    return AztecRoundStatus.fromJson(await engine.call('roundLogs', {'e3Id': poll.e3Id.toString()}, const Duration(minutes: 3)));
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

  /// Follows one ballot (a vote or a mask) the node accepted until a receipt settles it, and records the outcome per transaction in the
  /// phone's memory. One follower per transaction, whoever asks (the session that sent it, or the poll page after a restart).
  ///
  /// Only a receipt decides: included, or failed (the node dropped it, or it reverted). Everything else (a deadline, a node call that fails,
  /// an engine that was stopped or is starting again) leaves the ballot as it is and asks again later, sooner at first.
  Future<VoteConfirmation> confirmBallot(BigInt e3Id, String tx) {
    final running = _confirming[tx];
    if (running != null) return running;
    final follow = _follow(e3Id, tx).whenComplete(() => _confirming.remove(tx));
    return _confirming[tx] = follow;
  }

  Future<VoteConfirmation> _follow(BigInt e3Id, String tx) async {
    var pause = const Duration(seconds: 5);
    while (true) {
      try {
        final result = await engine.call('confirm', {'txHash': tx, 'timeoutSec': 120}, const Duration(minutes: 3));
        final state = result['state'];
        if (state == 'included' || state == 'failed') {
          final outcome = state == 'included' ? VoteOutcome.included : VoteOutcome.failed;
          await memory.update(e3Id, (m) => m.hasMask(tx) ? m.settleMask(tx, outcome) : m.settleVote(tx, outcome));
          return VoteConfirmation(outcome, blockNumber: result['blockNumber'] as int?, reason: result['error'] as String?);
        }
        debugPrint('[polls] ballot $tx is not settled yet: ${result['error']}');
      } catch (cause) {
        debugPrint('[polls] confirming $tx did not finish: $cause');
      }
      await Future<void>.delayed(pause);
      if (pause < const Duration(minutes: 1)) pause *= 2;
    }
  }

  /// Follows every vote and mask of the poll that no receipt has settled (after the app was closed, say).
  /// Completes when they are all settled, at once if there are none.
  Future<void> resumeConfirmations(BigInt e3Id, PollMemory remembered) =>
      Future.wait([for (final tx in remembered.pendingBallots) confirmBallot(e3Id, tx)]);

  RegistrationSession registration(Poll poll) => RegistrationSession(this, poll);

  CastSession cast(Poll poll, int option) => CastSession(this, poll, option: option);

  CastSession mask(Poll poll, MaskTarget target) => CastSession(this, poll, maskTarget: target);
}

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

/// Registers the phone's slot for a poll: a ZKPassport request bound to the phone's Aztec account, then the `register` transaction on Aztec.
///
/// The ZKPassport app opens from the request link and returns to this app; the proof arrives over ZKPassport's encrypted bridge, which
/// replays what was sent while this app was in the background.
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

  StreamSubscription<Map<String, dynamic>>? _passportEvents;
  StreamSubscription<EngineProgress>? _progress;
  bool _cancelled = false;

  /// Held from the start to the outcome of the registration transaction (done, failed or cancelled), not to the end of [run]: [run] returns
  /// once the ZKPassport app is open, and the proof and the transaction come later.
  final _screen = ScreenHold();

  bool get active => step != RegistrationStep.done && step != RegistrationStep.failed;

  void _set(RegistrationStep next, String text, {DateTime? since}) {
    step = next;
    detail = text;
    detailSince = since;
    if (!active) unawaited(_screen.release());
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
    await _screen.acquire();
    try {
      await _run();
    } catch (cause) {
      _fail(cause);
      // `_fail` is silent after a cancel, which still ends the registration.
      await _screen.release();
    }
  }

  Future<void> _run() async {
    final scope = poll.scope;
    if (scope == null) throw PollBlocked('The poll has no ZKPassport scope. Pull down to refresh and try again.');
    final status = await _polls.roundStatus(poll);
    if (!status.opened) {
      throw PollBlocked('The round is not open on Aztec yet: the keeper has not relayed it from Ethereum. Try again in a few minutes.');
    }
    // Made before anything is registered with it, so a crash cannot orphan a registration.
    final key = await _polls.secrets.slotKeyOrCreate(poll.e3Id);
    slot = key;
    if (status.isRegistered(key.address)) throw PollBlocked('This phone is already registered for the poll.');

    _set(RegistrationStep.preparing, 'Preparing your Aztec account and the prover');
    final address = await _polls.connect(onStep: (s) => _set(RegistrationStep.preparing, s.text, since: s.since));
    final rules = await _polls.engine.call('checkRules', {
      'nationalityMode': poll.rules.nationalityMode.index,
      'countries': poll.rules.countries,
      'nationalityCommitment': poll.rules.nationalityCommitment,
    });
    if (rules['ok'] != true) throw PollBlocked('${rules['reason']} Do not register for this poll.');
    final requirements = await _polls.engine.call('zkpassportRequirements');

    await _passportEvents?.cancel();
    _passportEvents = _polls.engine.passport.listen(_onPassport);
    _progress = _polls.engine.progress.listen((p) {
      if (step == RegistrationStep.registering) _set(RegistrationStep.registering, _progressText(p));
    });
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
    url = request['url'] as String;
    debugPrint('[polls] ZKPassport request ${request['requestId']}: $url');
    _set(RegistrationStep.waitingForPassport, 'Open the ZKPassport app to scan your document');
    await openPassportApp();
  }

  /// Opens the request in the ZKPassport app (a universal link), or in the browser when the app is not installed.
  Future<bool> openPassportApp() async {
    final link = url;
    if (link == null) return false;
    return launchUrl(Uri.parse(link), mode: LaunchMode.externalApplication).catchError((_) => false);
  }

  void _onPassport(Map<String, dynamic> event) {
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
        'preparing' => 'Running the transaction in the Aztec simulator',
        'proving' => 'Proving the transaction with native Barretenberg',
        'sending' => 'Sending the transaction to Aztec and waiting for a block',
        _ => p.detail ?? p.phase,
      };

  Future<void> _register(Map<String, dynamic> proof) async {
    if (step == RegistrationStep.registering || step == RegistrationStep.done) return;
    _set(RegistrationStep.registering, 'Proof received (${proof['name']}, circuits ${proof['version']}). Registering on Aztec');
    try {
      final result = await _polls.engine.call(
        'register',
        {
          'e3Id': poll.e3Id.toString(),
          'slot': slot!.address,
          'proof': {'proof': proof['proof'], 'vkeyHash': proof['vkeyHash'], 'version': proof['version']},
        },
        const Duration(minutes: 20),
      );
      txHash = result['txHash'] as String;
      debugPrint('[polls] registered: tx $txHash (${result['timings']}, pxe ${result['pxe']})');
      await _polls.memory.update(poll.e3Id, (memory) {
        memory
          ..registrationTx = txHash
          ..registeredAt = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      });
      _set(RegistrationStep.done, 'Registered on Aztec');
    } catch (cause) {
      _fail(cause);
    } finally {
      await _polls.engine.call('passport.cancel').catchError((Object _) => <String, dynamic>{});
    }
  }

  Future<void> cancel() async {
    _cancelled = true;
    await _screen.release();
    await _passportEvents?.cancel();
    await _progress?.cancel();
    await _polls.engine.call('passport.cancel').catchError((Object _) => <String, dynamic>{});
  }

  @override
  void dispose() {
    _cancelled = true;
    unawaited(_screen.release());
    unawaited(_passportEvents?.cancel());
    unawaited(_progress?.cancel());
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

/// Casts one ballot as the poll web app does (`submitBallot`): encrypts it to the poll's committee key, proves it natively, has the CRISP
/// server stage the ciphertext and attest its availability, and sends `cast` to the Aztec contract from this phone's account.
///
/// A vote is a signed one-hot ballot for the phone's own slot. A mask ([maskTarget]) is an unsigned all-zero ballot for any registered slot
/// (the phone's own or another voter's): the circuit adds it to the slot's current ciphertext, so the slot's choice is unchanged, and on Aztec
/// it looks like a vote or a re-vote. Both are staged with the phone's own slot key and spend one staging counter.
class CastSession extends ChangeNotifier {
  CastSession(this._polls, this.poll, {this.option, this.maskTarget}) : assert((option == null) != (maskTarget == null), 'a vote or a mask, not both');

  final AztecPolls _polls;
  final Poll poll;

  /// The option voted for; `null` for a mask.
  final int? option;

  /// Whose slot is masked; `null` for a vote.
  final MaskTarget? maskTarget;

  bool get isMask => maskTarget != null;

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
      ...timings.entries.map((e) => '  ${e.key}: ${(e.value / 1000).toStringAsFixed(1)} s'),
    ].join('\n');
  }

  /// Held from the start of the vote to the receipt of its transaction (or its failure, or the panel closing).
  final _screen = ScreenHold();

  Future<void> run() async {
    stopwatch.start();
    _perfFrom;
    await _screen.acquire();
    final progress = _polls.engine.progress.listen((p) {
      if (step == CastStep.transaction) _enter(CastStep.transaction, RegistrationSession._progressText(p));
    });
    try {
      await _run();
    } catch (cause) {
      debugPrint('[polls] cast failed: $cause');
      error = '$cause';
      errorDetail = cause is EngineException ? cause.diagnostics : null;
      errorReport = cause is EngineException ? cause.report : null;
      await _screen.release();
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

  Future<void> _run() async {
    final e3Id = poll.e3Id;
    final polls = _polls;
    _enter(CastStep.check, 'Reading the round from Ethereum, Aztec and the CRISP server');
    if (poll.paramSet != AztecPollConfig.paramSet) {
      throw PollBlocked('The poll uses BFV parameter set ${poll.paramSet}; this app has circuits for set ${AztecPollConfig.paramSet} only.');
    }
    final key = await polls.secrets.slotKey(e3Id);
    if (key == null) throw PollBlocked('This phone does not hold the key of a slot registered for this poll, so it cannot ${isMask ? 'add a mask' : 'sign a ballot'}.');
    final status = await _timed('round logs from Aztec', () => polls.roundStatus(poll));
    if (!status.opened) throw PollBlocked('The round is not open on Aztec yet.');
    final committee = status.committeeKey;
    if (!status.keyPublished || committee == null) throw PollBlocked('The committee key has not reached Aztec yet.');
    if (BigInt.parse(committee) != BigInt.parse(poll.committeeKeyCommitment)) {
      throw PollBlocked('The committee key on Aztec is not the one Interfold published for this poll.');
    }
    if (!status.isRegistered(key.address)) throw PollBlocked("This phone's slot is not registered for this poll yet.");
    // The slot written: the phone's own for a vote, the masked registrant's for a mask.
    final slot = isMask ? maskSlot(maskTarget!, ownSlot: key.address, members: status.members) : key.address;
    maskedSlot = isMask ? slot : null;
    final wiring = await _timed('server wiring', () => polls.serverWiring());
    final memory = await polls.memory.read(e3Id);
    if (memory.stagingUsed >= wiring.stagingMaxRequests) {
      throw PollBlocked('This slot has used all ${wiring.stagingMaxRequests} ballots and masks the CRISP server accepts from one voter in a poll.');
    }

    // The committee key from the server, accepted only if it matches the on-chain commitment: encrypting to another key would let its
    // supplier read the ballot.
    final publicKey = await _timed('committee key from the server', () => polls.server.committeeKey(e3Id));
    if (publicKey == null) throw PollBlocked('The server has no committee key for this round yet.');
    const preset = Preset.insecure64;
    final commitment = await _timed('committee key commitment', () => committeeKeyCommitment(preset: preset, publicKey: publicKey));
    if (BigInt.parse(commitment) != BigInt.parse(poll.committeeKeyCommitment)) {
      throw PollBlocked("The committee key the server returned does not match the poll's on-chain commitment. Not voting.");
    }

    await _timed('engine connect', () => polls.connect(onStep: (s) => _enter(CastStep.check, s.text, since: s.since)));
    final onChain = await _timed('round and slot on Aztec', () => polls.engine.call('roundOnChain', {'e3Id': e3Id.toString(), 'slot': slot}, const Duration(minutes: 3)));
    final round = onChain['round'] as Map<String, dynamic>?;
    if (round == null) throw PollBlocked('The round is not open on Aztec yet.');
    if (onChain['slotRegistered'] != true) throw PollBlocked(isMask ? 'That slot is not registered for this poll.' : "This phone's slot is not registered for this poll yet.");
    final credits = BigInt.parse(round['credits'].toString());

    // The head of the slot: the end of its chain of committed inputs. A new input has to name it as its parent or the tally drops it, so
    // a head that cannot be resolved is an error, never an empty slot.
    final headInfo = (await _timed('slot head', () => polls.engine.call('slotHead', {'e3Id': e3Id.toString(), 'slot': slot})))['head'] as Map<String, dynamic>?;
    SlotHead? head;
    if (headInfo != null) {
      final wanted = (headInfo['encryptedVoteHash'] as String).toLowerCase();
      final local = memory.ciphertexts[wanted];
      if (local != null && (await keccak256Hex(data: fromHex(local))).toLowerCase() == wanted) {
        head = SlotHead(fromHex(local), (headInfo['index'] as num).toInt());
      } else {
        final served = await polls.server.previousCiphertext(e3Id, slot);
        if (served == null || served.index != headInfo['index'] || (await keccak256Hex(data: served.ciphertext)).toLowerCase() != wanted) {
          throw PollBlocked(
            "This slot's latest ballot is on Aztec, but the CRISP server cannot serve it yet: it reads Aztec once an epoch is proven, "
            'about one to two hours after the ballot. Try again later.',
          );
        }
        head = served;
      }
    }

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
        balance: credits.toString(),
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
    final signature = isMask ? await maskSignature() : await signBallot(privateKey: key.privateKey, digestHex: digest);
    final inputs = await attachSignature(preparedInputsJson: prepared.inputsJson, digestHex: digest, signatureHex: signature);
    await Srs.ensure();
    final proofs = await proveBase(preset: preset, census: Census.merkle, inputsJson: inputs);
    timings['prove_ballot'] = watch.elapsedMilliseconds;
    timings['prove_encryption_native'] = proofs.timings.proveEncryptionMs.toInt();
    timings['prove_ballot_native'] = proofs.timings.proveBallotMs.toInt();
    // The values the contract will check, so a mistake fails here and not in a rejected transaction.
    final pi = [for (final value in proofs.ballot.publicInputs) _field(value)];
    if (pi.length != 10) throw StateError('The ballot proof has ${pi.length} public inputs, expected 10.');
    if (proofs.encryption.publicInputs.length != 3) throw StateError('The encryption proof has an unexpected number of public inputs.');
    for (final proof in [proofs.encryption, proofs.ballot]) {
      // The sizes `cast` takes: a 115-field verification key and a 410-field proof of a `noir-recursive-no-zk` circuit.
      if (proof.vkFields.length != 115 || proof.proofFields.length != 410) {
        throw StateError('A ballot proof has ${proof.vkFields.length} key fields and ${proof.proofFields.length} proof fields, expected 115 and 410.');
      }
    }
    if (pi[4] != censusRoot) throw StateError('The proof was made against a different census root than the one rebuilt from the logs.');
    if (pi[7] != _field(prepared.ctCommitment)) throw StateError('The proof commits to a different ciphertext than the one prepared.');

    // ------------------------------------------------------------------------------------------------------
    _enter(CastStep.pass, 'Proving you hold a registered slot, without saying which');
    // The counter is consumed before staging: a refused or lost staging used its pass.
    final counter = memory.stagingUsed;
    await polls.memory.update(e3Id, (m) => m.stagingUsed = counter + 1);
    final staged = await polls.engine.call(
      'stage',
      {
        'serverUrl': polls.config.serverUrl,
        'l1ChainId': polls.config.chainId,
        'program': poll.program,
        'e3Id': e3Id.toString(),
        'slot': slot,
        'ciphertext': '0x${toHex(prepared.encryptedVote)}',
        'ciphertextCommitment': prepared.ctCommitment,
        'parentIndexPlusOne': prepared.parentIndexPlusOne.toInt(),
        'census': {'root': status.censusRoot, 'leaves': status.censusLeaves},
        'credits': credits.toString(),
        'maxRequests': wiring.stagingMaxRequests,
        'counter': counter,
        'slotKey': key.privateKeyHex,
        'availabilitySigner': wiring.signer,
      },
      const Duration(minutes: 10),
    );
    debugPrint('[polls] staging ${staged['timings']}');
    timings['staging_pass'] = (staged['timings'] as Map<String, dynamic>)['staging_pass'] as int;
    timings['stage_input'] = (staged['timings'] as Map<String, dynamic>)['stage_input'] as int;
    final attestation = staged['attestation'] as Map<String, dynamic>;

    // ------------------------------------------------------------------------------------------------------
    _enter(CastStep.transaction, 'Running the transaction in the Aztec simulator');
    watch.reset();
    final result = await polls.engine.call(
      'cast',
      {
        'e3Id': e3Id.toString(),
        'encryptionVk': proofs.encryption.vkFields,
        'encryptionProof': proofs.encryption.proofFields,
        'encryptionPublicInputs': proofs.encryption.publicInputs,
        'crispVk': proofs.ballot.vkFields,
        'crispProof': proofs.ballot.proofFields,
        'slot': slot,
        'ctCommitment': prepared.ctCommitment,
        'encryptedVoteHash': attestation['encryptedVoteHash'],
        'parentIndexPlusOne': prepared.parentIndexPlusOne.toInt(),
        'prevCommitment': pi[0].toString(),
        'censusRoot': status.censusRoot,
        'attestation': attestation,
        'encryptedVote': '0x${toHex(prepared.encryptedVote)}',
        'stagingCounter': counter,
      },
      const Duration(minutes: 30),
    );
    txHash = result['txHash'] as String;
    timings['transaction'] = watch.elapsedMilliseconds;
    debugPrint('[polls] cast tx $txHash (${result['timings']}, pxe ${result['pxe']})');

    // From here the slot's head is this ciphertext, whatever happens next.
    final sentTx = result['txHash'] as String;
    await polls.memory.update(e3Id, (m) {
      m.ciphertexts[(attestation['encryptedVoteHash'] as String).toLowerCase()] = toHex(prepared.encryptedVote);
      final at = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      // A mask is kept apart from the votes: it never changes the phone's current vote.
      if (isMask) {
        m.recordMask(sentTx, at, slot);
      } else {
        m.recordVote(sentTx, at, option!);
      }
    });
    startedAt.putIfAbsent(CastStep.done, () => stopwatch.elapsed);
    step = CastStep.done;
    detail = isMask ? 'The Aztec node accepted your mask' : 'The Aztec node accepted your ballot';
    notifyListeners();
    unawaited(_watch(sentTx));
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(_screen.release());
    super.dispose();
  }

  /// Follows the ballot until a receipt settles it (see [AztecPolls.confirmBallot]). One that failed is already out of the phone's memory
  /// (as the current vote, or as the last mask); the voter is told to send it again.
  Future<void> _watch(String hash) async {
    final watch = Stopwatch()..start();
    final result = await _polls.confirmBallot(poll.e3Id, hash);
    timings['confirm'] = watch.elapsedMilliseconds;
    await _screen.release();
    if (result.outcome == VoteOutcome.included) {
      confirmation = CastConfirmation.included;
      blockNumber = result.blockNumber;
    } else {
      confirmation = CastConfirmation.failed;
      error = isMask
          ? 'Aztec did not include your mask: ${result.reason}. Nothing else changed. Add it again.'
          : 'Aztec did not include your ballot: ${result.reason}. Your vote was not counted. Vote again.';
    }
    debugPrint('[polls] cast tx $hash ${confirmation.name} in ${watch.elapsedMilliseconds} ms');
    if (!_disposed) notifyListeners();
  }
}
