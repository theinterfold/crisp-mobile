import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_wkwebview/webview_flutter_wkwebview.dart';

import 'aztec_config.dart';
import 'background_work.dart';
import 'loopback_server.dart';

/// What the engine reports while a command runs: `phase` is `preparing`, `proving`, `sending`, `pass` or `staging`.
class EngineProgress {
  const EngineProgress(this.phase, this.detail);
  final String phase;
  final String? detail;
}

/// A transaction the worker proved and has not sent yet: the host saves it before the worker may send it (see `checkpointTx` in worker.ts).
class ProvenTx {
  const ProvenTx({required this.txHash, required this.expiresAt, required this.txBase64, this.actionId});

  /// `0x` + 64 hex digits.
  final String txHash;

  /// The include-by time of the transaction, unix seconds.
  final int expiresAt;

  /// `Tx.toBuffer()`, base64.
  final String txBase64;

  /// The action whose command proved the transaction (the `actionId` that command was given), or `null` when it was given none. A saver
  /// saves it only for that action.
  final String? actionId;
}

/// A fee ticket the CRISP server issued to the worker for an action's transaction, with the keys of the throwaway account it is for. The host
/// keeps both with the action (see `checkpointTicket` in worker.ts): the server hands a credential one ticket at a time, so a retry or a
/// resume must reuse this one with this account.
class IssuedTicket {
  const IssuedTicket({required this.ticket, required this.account, this.actionId});

  /// `{ ticketId, expiresAt, maxL2Gas, maxDaGas, signature }`, as the server answered.
  final Map<String, dynamic> ticket;

  /// `{ secret, salt, signingKey }` of the account the ticket is for.
  final Map<String, dynamic> account;
  final String? actionId;
}

/// A command the page or the worker refused.
class EngineException implements Exception {
  EngineException(this.command, this.message, {this.diagnostics, this.report});
  final String command;
  final String message;

  /// Where the worker failed: the error's name, the last steps the worker took and its stack. Shown behind the message, so
  /// a screenshot of the error says which store or call failed.
  final String? diagnostics;

  /// The same in full for a bug report: the name, every step the worker recorded and the whole stack.
  final String? report;

  @override
  String toString() => '$message ($command)';
}

/// The last [capacity] entries of a log, counted from the start: a session notes [total] when it begins and later asks for [since] it, which
/// stays right after old entries were dropped.
class LogTail {
  LogTail(this.capacity);

  final int capacity;
  final _lines = <String>[];
  var _dropped = 0;

  int get total => _dropped + _lines.length;

  void add(String line) {
    _lines.add(line);
    if (_lines.length > capacity) {
      _lines.removeAt(0);
      _dropped++;
    }
  }

  List<String> since(int mark) => mark >= _dropped ? _lines.sublist(mark - _dropped) : List.of(_lines);
}


/// The Aztec engine: the poll web app's Aztec stack (PXE, wallet, `CrispAztec`, staging pass, ZKPassport SDK) running in a hidden WebView,
/// served from the app itself. Every proof of the engine is made by the app's native Barretenberg, through the loopback server.
///
/// ```text
/// Dart ──runJavaScript──► page ──postMessage──► Web Worker (Aztec, bb.js backend = fetch /__bbapi)
///      ◄──JavaScriptChannel──┘ ◄──────────────────┘          │
/// native Barretenberg (crisp_core) ◄── LoopbackServer ◄──────┘
/// ```
class AztecEngine with WidgetsBindingObserver {
  AztecEngine(this.config) {
    WidgetsBinding.instance.addObserver(this);
  }

  final AztecPollConfig config;

  /// The WebView hosting the engine, for [EngineHost]. `null` until [ensureStarted] ran.
  final controller = ValueNotifier<WebViewController?>(null);

  final _pending = <int, Completer<Object?>>{};
  final _progress = StreamController<EngineProgress>.broadcast();
  final _restarted = StreamController<void>.broadcast();
  final _passport = StreamController<Map<String, dynamic>>.broadcast();
  final _logs = <String>[];

  /// Where the time of each command went, one block per command (see `web/src/perf.ts`): wall time, node calls, sync and the ACVM's
  /// compute against its oracle waits, per phase. Sessions copy the part that belongs to them.
  ///
  /// It also holds the diagnostics lines in the order they happened, each with the phone's clock: the Dart side of every native proving
  /// request (`dart bbapi#…`), the app's lifecycle, and what the page and the worker report of themselves (`page`, `worker`: their
  /// visibility, and event-loop stalls of a second or more with the time they ended).
  final perfLog = LogTail(800);

  /// Adds a line, stamped with the phone's clock, to [perfLog]. Debug builds, and builds with `--dart-define=DIAG_ACTION=true`, also print it
  /// (`adb logcat -s flutter`, Xcode's console), so a test run can be read without the app's "Copy timings".
  void trace(String line) {
    final stamped = '${DateTime.now().toIso8601String().substring(11, 23)} $line';
    perfLog.add(stamped);
    if (kDebugMode || const bool.fromEnvironment('DIAG_ACTION')) debugPrint('[trace] $stamped');
  }

  final _sockets = <int, WebSocket>{};
  var _nextId = 1;
  Future<void>? _starting;
  var _pageReady = Completer<void>();
  var _workerReady = Completer<void>();
  LoopbackServer? _server;
  Completer<void>? _paused;

  /// Called when [pause] has torn the engine down: whatever the host remembers of its state (the account, the worker's init) is gone.
  VoidCallback? onStopped;

  /// Called with each transaction the worker proved, before it is sent. The worker waits until this returns: the action writes the
  /// transaction and its hash down, so a restart never sends a second transaction for the same action. If it throws, the transaction is
  /// not sent.
  Future<void> Function(ProvenTx tx)? onTxProven;

  /// Called with each fee ticket the worker was issued, before it builds the transaction. The worker waits until this returns: the action
  /// writes the ticket and its account down, so a retry or a restart reuses them. If it throws, the transaction is not built.
  Future<void> Function(IssuedTicket ticket)? onTicketIssued;

  /// Counts the engines made so far (it advances when one is torn down): a checkpoint belongs to the worker that made it.
  var _generation = 0;

  Future<void> _checkpointTx(Map<String, dynamic> message) async {
    final id = message['id'];
    final tx = ProvenTx(
      txHash: message['txHash'] as String,
      expiresAt: int.parse(message['expirationTimestamp'] as String),
      txBase64: message['tx'] as String,
      actionId: message['actionId'] as String?,
    );
    final generation = _generation;
    try {
      final save = onTxProven;
      // Without a saver nothing was written down: no ack, so the worker does not send a transaction that could not be resumed.
      if (save == null) throw StateError('No action owns this transaction to save it.');
      await save(tx);
      trace('checkpoint: the proven transaction ${tx.txHash.substring(0, 10)}… (${(tx.txBase64.length * 3 / 4 / 1024).round()} KB) is saved');
      _answerCheckpoint(id, generation, saved: true);
    } catch (error) {
      // No ack: the worker is told to drop the transaction instead of waiting for the ack that will not come.
      trace('checkpoint: could not save the proven transaction ${tx.txHash.substring(0, 10)}…: $error');
      _answerCheckpoint(id, generation, saved: false);
    }
  }

  Future<void> _checkpointTicket(Map<String, dynamic> message) async {
    final id = message['id'];
    final generation = _generation;
    try {
      final save = onTicketIssued;
      if (save == null) throw StateError('No action owns this ticket to save it.');
      await save(IssuedTicket(
        ticket: Map<String, dynamic>.from(message['ticket'] as Map),
        account: Map<String, dynamic>.from(message['account'] as Map),
        actionId: message['actionId'] as String?,
      ));
      trace('checkpoint: the fee ticket is saved');
      _answerCheckpoint(id, generation, saved: true);
    } catch (error) {
      trace('checkpoint: could not save the fee ticket: $error');
      _answerCheckpoint(id, generation, saved: false);
    }
  }

  /// Tells the worker whether its checkpoint [id] was saved (`ack`) or refused (`nack`: it does not send the transaction). Only the worker
  /// that made the checkpoint is answered: a replacement counts its checkpoints from 1 again, so an answer for the old one would release
  /// another's. The check and the message are one step, with nothing awaited between them: the engine cannot be replaced in between.
  void _answerCheckpoint(Object? id, int generation, {required bool saved}) {
    final web = controller.value;
    if (generation != _generation || web == null) {
      trace('checkpoint: the engine that proved this transaction was replaced; the saved transaction is kept, no answer sent');
      return;
    }
    final message = jsonEncode(jsonEncode({'id': _nextId++, 'cmd': saved ? 'ack' : 'nack', 'args': {'id': id}}));
    unawaited(web.runJavaScript('window.engine.recv($message);').catchError((Object error) => trace('checkpoint: could not tell the worker: $error')));
  }

  /// What the engine reports while a command runs.
  Stream<EngineProgress> get progress => _progress.stream;

  /// Fires when the system ended the engine's WebView process (see [EngineRestarted]): what the page held in memory, such as a ZKPassport
  /// request waiting for its proof, is gone.
  Stream<void> get restarted => _restarted.stream;

  /// Events of the ZKPassport request: `bridgeConnected`, `requestReceived`, `generatingProof`, `rejected`, `error` and `proof`.
  Stream<Map<String, dynamic>> get passport => _passport.stream;

  /// The recent log lines of the page and the worker.
  List<String> get logs => List.unmodifiable(_logs);

  /// The origin of the WebView, which its IndexedDB and OPFS belong to.
  String get origin => 'http://127.0.0.1:${_server?.port}';

  /// Starts the loopback server and the WebView, and waits for the page. Safe to call again. While the engine is [pause]d it waits for
  /// [resume] and then starts.
  Future<void> ensureStarted() {
    final paused = _paused;
    if (paused != null) return paused.future.then((_) => ensureStarted());
    final stopping = _stopping;
    if (stopping != null) return stopping.then((_) => ensureStarted());
    final running = _starting;
    if (running != null) return running;
    late final Future<void> started;
    started = _start().catchError((Object error) {
      // Only the start that is still current gives up its place: a failed old start must not clear the one that replaced it.
      if (identical(_starting, started)) _starting = null;
      throw error;
    });
    return _starting = started;
  }

  /// Tears the engine down (the WebView, its page and worker, the loopback server) to give its memory back, for a job that needs all of
  /// it: the Ethereum ballot proof. Commands in flight fail; [ensureStarted] waits until [resume], then starts the engine again, which
  /// reopens the persistent PXE store.
  Future<void> pause() async {
    if (_paused != null) return;
    _paused = Completer<void>();
    await _tearDown(StateError('The engine was paused for a ballot proof.'));
  }

  /// The engine's WebView, page and worker are gone: the commands in flight fail with [error] and [ensureStarted] makes a new engine.
  Future<void> _tearDown(Object error) {
    late final Future<void> done;
    done = _tearDownNow(error).whenComplete(() {
      if (identical(_stopping, done)) _stopping = null;
    });
    return _stopping = done;
  }

  /// The teardown in progress: [ensureStarted] waits for it, so nothing starts on top of a server that is still stopping.
  Future<void>? _stopping;

  Future<void> _tearDownNow(Object error) async {
    _generation++;
    _starting = null;
    // First, what the host remembers of this engine (the worker's init, the account): a command that retries after the failure below must
    // find the engine not ready and start it again, not call a controller that is already gone.
    onStopped?.call();
    controller.value = null;
    final oldPageReady = _pageReady;
    final oldWorkerReady = _workerReady;
    _pageReady = Completer<void>();
    _workerReady = Completer<void>();
    // Whoever waits for the old engine to be ready learns it is gone, instead of timing out on a completer nobody completes.
    for (final ready in [oldPageReady, oldWorkerReady]) {
      if (ready.isCompleted) continue;
      ready.future.ignore();
      ready.completeError(error);
    }
    if (error is EngineRestarted) _restarted.add(null);
    for (final completer in _pending.values) {
      if (!completer.isCompleted) completer.completeError(error);
    }
    _pending.clear();
    for (final socket in _sockets.values) {
      unawaited(socket.close().catchError((Object _) {}));
    }
    _sockets.clear();
    final server = _server;
    _server = null;
    await server?.stop();
  }

  /// The system ended the WebView's WebContent process (memory pressure, or a crash while the app was suspended). Everything the page and the
  /// worker held in memory is gone; what the PXE saved in the page's storage stays. A running action fails with [EngineRestarted], and
  /// resumes from its last saved step on a new engine.
  void _contentProcessEnded(WebViewController web, String why) {
    if (controller.value != web || _paused != null) return;
    trace('the engine WebView process ended: $why');
    unawaited(_tearDown(EngineRestarted(why)));
  }

  // -----------------------------------------------------------------------------------------------------------
  // Background diagnostics
  // -----------------------------------------------------------------------------------------------------------

  AppLifecycleState? _lifecycle;

  /// The app's lifecycle state now: the observer only hears changes, so before the first one the binding's own state is read.
  String get _lifecycleName => (_lifecycle ?? WidgetsBinding.instance.lifecycleState)?.name ?? 'unknown';
  Timer? _watchdog;
  DateTime? _pingSent;
  var _stallLogged = false;
  var _lastOkLine = DateTime.fromMillisecondsSinceEpoch(0);

  /// While an action runs, asks the page every 5 s whether it answers and says in the trace when it does not: a WebView WebKit suspended in
  /// the background answers nothing until the app is in the foreground again, which is how a run on a phone shows whether the engine kept
  /// working in the background. Lines: the page's answer time when it is 2 s or more, a page silent for 10 s, and an "ok" line a minute.
  void watchPage(bool on) {
    _watchdog?.cancel();
    _watchdog = null;
    _pingSent = null;
    if (!on) return;
    trace('watchdog on (app $_lifecycleName)');
    _watchdog = Timer.periodic(const Duration(seconds: 5), (_) => _ping());
  }

  void _ping() {
    final now = DateTime.now();
    final sent = _pingSent;
    if (sent != null) {
      final silent = now.difference(sent);
      if (silent >= const Duration(seconds: 10) && !_stallLogged) {
        _stallLogged = true;
        trace('watchdog: the page has not answered for ${silent.inSeconds} s (app $_lifecycleName)');
      }
      return;
    }
    if (controller.value == null) return;
    _pingSent = now;
    call('ping', const {}, const Duration(minutes: 5)).then((answer) {
      final took = DateTime.now().difference(now);
      if (_stallLogged || took >= const Duration(seconds: 2)) {
        trace('watchdog: the page answered after ${(took.inMilliseconds / 1000).toStringAsFixed(1)} s (page ${answer['visibility']}, app $_lifecycleName)');
        _lastOkLine = DateTime.now();
      } else if (DateTime.now().difference(_lastOkLine) >= const Duration(minutes: 1)) {
        trace('watchdog: the page answers in ${took.inMilliseconds} ms (page ${answer['visibility']}, app $_lifecycleName)');
        _lastOkLine = DateTime.now();
      }
    }, onError: (Object _) {}).whenComplete(() {
      _pingSent = null;
      _stallLogged = false;
    });
  }

  /// iOS: tells WebKit the engine's web view is never to be suspended for being idle (`WKPreferences.inactiveSchedulingPolicy`), and logs
  /// what the platform did. The native side finds the web view in the window, which the host builds a few frames after the controller is set.
  Future<void> _applyEnginePolicy() async {
    if (!Platform.isIOS) return;
    for (var attempt = 0; attempt < 10; attempt++) {
      await Future<void>.delayed(const Duration(milliseconds: 300));
      final result = await BackgroundService.instance.applyEnginePolicy();
      if (result.startsWith('no web view')) continue;
      trace('web view scheduling policy: $result');
      return;
    }
    trace('web view scheduling policy: the web view was not found in the window');
  }

  /// Lets the engine start again after [pause].
  void resume() {
    final paused = _paused;
    _paused = null;
    if (paused != null && !paused.isCompleted) paused.complete();
  }

  Future<void> _start() async {
    final generation = _generation;
    // This engine's own wait: the teardown that replaces it also ends it (see [_tearDownNow]).
    final pageReady = _pageReady;
    void replaced() {
      if (generation != _generation) throw EngineRestarted('the engine was replaced while it started');
    }

    final server = LoopbackServer(onControl: kDebugMode || const bool.fromEnvironment('ENGINE_CTL') ? _control : null, onTrace: trace);
    await server.start();
    if (generation != _generation) {
      await server.stop();
      replaced();
    }
    _server = server;

    final web = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..addJavaScriptChannel('Engine', onMessageReceived: (message) => _fromPage(message.message));
    web.setNavigationDelegate(
      NavigationDelegate(
        onWebResourceError: (error) {
          if (error.errorType == WebResourceErrorType.webContentProcessTerminated) _contentProcessEnded(web, error.description);
        },
      ),
    );
    // Debug builds, or `--dart-define=ENGINE_INSPECT=true`: Safari > Develop > <iPhone> shows the engine page and its
    // worker console. Off otherwise: the page holds the Aztec account keys.
    final platform = web.platform;
    if (platform is WebKitWebViewController && (kDebugMode || const bool.fromEnvironment('ENGINE_INSPECT'))) {
      await platform.setInspectable(true);
    }
    await web.loadRequest(Uri.parse('http://127.0.0.1:${server.port}/index.html'));
    if (_paused != null) {
      await server.stop();
      throw StateError('The engine was paused for a ballot proof.');
    }
    controller.value = web;
    unawaited(_applyEnginePolicy());
    await pageReady.future.timeout(const Duration(seconds: 60), onTimeout: () => throw StateError('The engine page did not start.'));
    replaced();
    await call('l1.init', {
      'chainId': config.chainId,
      'rpcUrl': config.rpcUrl,
      'board': config.board,
      'interfold': config.interfold,
      'ipfsGateway': config.ipfsGateway,
    });
  }

  /// Runs a command of the page (`l1.*`, `passport.*`, `env`) or of the Aztec worker and returns its JSON result.
  Future<Object?> callRaw(String cmd, [Map<String, dynamic> args = const {}, Duration timeout = const Duration(minutes: 5)]) async {
    if (_wasBackgrounded) await _checkServer();
    // The engine this command is for: read after the wait above and checked again after the one below, so a command never runs on an engine
    // that replaced the one it was started for.
    final generation = _generation;
    final web = controller.value;
    if (web == null) throw StateError('The engine is not started.');
    // Commands of the worker wait until its module is loaded; the page answers its own at once. The wait ends with [EngineRestarted] when
    // the engine it waits for is torn down (see [_tearDownNow]).
    if (!cmd.startsWith('l1.') && !cmd.startsWith('passport.') && cmd != 'env' && cmd != 'ping') {
      await _workerReady.future.timeout(const Duration(seconds: 60), onTimeout: () => throw StateError('The Aztec worker did not start.'));
      if (generation != _generation) throw EngineRestarted('the engine was replaced while $cmd waited for its worker');
    }
    final id = _nextId++;
    final completer = Completer<Object?>();
    _pending[id] = completer;
    if (kDebugMode) debugPrint('[engine] call #$id $cmd');
    await web.runJavaScript('window.engine.recv(${jsonEncode(jsonEncode({'id': id, 'cmd': cmd, 'args': args}))});');
    final watch = Stopwatch()..start();
    try {
      while (true) {
        try {
          return await completer.future.timeout(timeout);
        } on TimeoutException {
          // While an action (a vote, a registration) holds the app, a command that did not answer in time is not a failed command: the phone
          // may have frozen the app in the background, and the worker goes on when it is let run. Giving up here would show a vote that is
          // still being made as failed (and let the voter start another) while the worker still holds it. The command is waited for; the
          // action's own steps and the trace show where it stands.
          if (!BackgroundService.instance.active) rethrow;
          trace('$cmd #$id: no answer after ${watch.elapsed.inSeconds} s; the action is still running, so it is waited for (app $_lifecycleName)');
          unawaited(BackgroundService.instance.logState('$cmd #$id waiting'));
        }
      }
    } finally {
      _pending.remove(id);
    }
  }

  /// [callRaw] for the commands whose result is a JSON object.
  Future<Map<String, dynamic>> call(String cmd, [Map<String, dynamic> args = const {}, Duration timeout = const Duration(minutes: 5)]) async =>
      ((await callRaw(cmd, args, timeout)) as Map<String, dynamic>?) ?? const {};

  void _fromPage(String raw) {
    final message = jsonDecode(raw) as Map<String, dynamic>;
    switch (message['type']) {
      case 'pageReady':
        if (!_pageReady.isCompleted) _pageReady.complete();
      case 'ready':
        if (!_workerReady.isCompleted) _workerReady.complete();
      case 'result':
        if (kDebugMode) debugPrint('[engine] result #${message['id']} ${message['cmd']} ok=${message['ok']}');
        final completer = _pending[message['id']];
        if (completer == null) return;
        _recordPerf(message);
        if (message['ok'] == true) {
          completer.complete(message['result']);
        } else {
          completer.completeError(EngineException(message['cmd'] as String, message['error'] as String? ?? 'unknown error', diagnostics: _diagnostics(message), report: _report(message)));
        }
      case 'progress':
        _progress.add(EngineProgress(message['phase'] as String, message['detail'] as String?));
      case 'passport':
        debugPrint('[engine] passport event: ${message['event']}');
        _passport.add(message..remove('type'));
      case 'txProven':
        unawaited(_checkpointTx(message));
      case 'ticketIssued':
        unawaited(_checkpointTicket(message));
      case 'ws':
        unawaited(_socketCommand(message));
      case 'diag':
        trace('${message['source']}: ${message['text']}');
      case 'log':
        final line = '${message['level']} ${message['text']}';
        _logs.add(line);
        if (_logs.length > 400) _logs.removeRange(0, 100);
        if (message['level'] != 'debug') debugPrint('[engine] $line');
    }
  }

  void _recordPerf(Map<String, dynamic> message) {
    final phases = message['perf'] as List<dynamic>?;
    if (phases == null) return;
    String sec(num ms) => (ms / 1000).toStringAsFixed(1);
    final lines = <String>['${message['cmd']} (${message['ok'] == true ? 'ok' : 'failed'}) ${sec((message['wallMs'] as num?) ?? 0)} s'];
    for (final p in phases.cast<Map<String, dynamic>>()) {
      final rpc = p['rpc'] as Map<String, dynamic>;
      final sync = p['sync'] as Map<String, dynamic>;
      final anchor = p['anchor'] as Map<String, dynamic>;
      final acvm = p['acvm'] as Map<String, dynamic>;
      final retries = p['retries'] as Map<String, dynamic>?;
      final lag = p['lag'] as Map<String, dynamic>?;
      final wall = p['wallMs'] as num;
      final stalled = lag != null && (lag['maxMs'] as num) >= 250;
      final retried = retries != null && (retries['n'] as num) > 0;
      if (wall < 500 && rpc['calls'] == 0 && sync['n'] == 0 && acvm['runs'] == 0 && !stalled && !retried) continue;
      final parts = <String>[
        'wall ${sec(wall)} s',
        if ((rpc['calls'] as num) > 0) 'node ${rpc['calls']} calls ${sec(rpc['ms'] as num)} s (${(rpc['top'] as List<dynamic>).join(', ')})',
        if ((sync['n'] as num) > 0) 'sync ${sync['n']}x ${sec(sync['ms'] as num)} s',
        if ((anchor['n'] as num) > 0) 'anchor ${anchor['n']}x ${sec(anchor['ms'] as num)} s',
        if ((acvm['runs'] as num) > 0)
          'acvm ${acvm['runs']} runs: compute ${sec(acvm['cpuMs'] as num)} s + oracles ${sec(acvm['oracleMs'] as num)} s, up to ${acvm['maxConcurrent']} at once',
        if (retries != null && (retries['n'] as num) > 0) 'node retries ${retries['n']} (first: ${retries['first']})',
        // The worker's event loop: a timer that fires seconds late means the worker (or the WebView) was stalled, not the network.
        if (lag != null && (lag['maxMs'] as num) >= 250) 'worker stalled up to ${sec(lag['maxMs'] as num)} s (${lag['stalls']} times over 0.25 s)',
      ];
      lines.add('  ${p['phase']}: ${parts.join(' · ')}');
    }
    final result = message['result'];
    if (result is Map<String, dynamic>) {
      // What the native prover did (calls, total and longest call per bbapi command) and what the PXE reported of itself.
      final bb = result['bbCalls'];
      if (bb is Map && bb.isNotEmpty) {
        final calls = bb.entries.cast<MapEntry<String, dynamic>>().where((e) => ((e.value as Map)['ms'] as num) >= 200).toList()
          ..sort((a, b) => ((b.value as Map)['ms'] as num).compareTo((a.value as Map)['ms'] as num));
        lines.add('  native prover: ${calls.map((e) => '${e.key} ${(e.value as Map)['n']}x ${sec((e.value as Map)['ms'] as num)} s (longest ${sec((e.value as Map)['max'] as num)} s)').join(', ')}');
      }
      final pxe = result['pxe'];
      if (pxe is Map) {
        String list(Object? ms) => ((ms as List<dynamic>?) ?? const []).map((v) => sec(v as num)).join('/');
        lines.add('  pxe: simulation ${list(pxe['simulateMs'])} s · kernel witnesses ${list(pxe['witnessMs'])} s · ClientIVC ${list(pxe['chonkMs'])} s');
      }
      final inner = result['timings'];
      if (inner is Map) lines.add('  command timings: ${inner.entries.map((e) => '${e.key} ${sec(e.value as num)} s').join(', ')}');
    }
    perfLog.add(lines.join('\n'));
    debugPrint('[perf] ${lines.join('\n')}');
  }

  /// `Name · steps: 12s register: read the round, … · first stack lines`, from a failed result of the worker.
  static String? _diagnostics(Map<String, dynamic> message) {
    final stack = ((message['stack'] as String?) ?? '').split('\n').where((l) => l.trim().isNotEmpty).take(6).map((l) => l.trim()).join(' | ');
    final all = (message['steps'] as List<dynamic>?) ?? const [];
    final steps = all.skip(all.length > 8 ? all.length - 8 : 0).join(', ');
    final parts = [
      if ((message['errorName'] as String?)?.isNotEmpty ?? false) message['errorName'] as String,
      if (steps.isNotEmpty) 'steps: $steps',
      if (stack.isNotEmpty) stack,
    ];
    return parts.isEmpty ? null : parts.join(' · ');
  }

  /// `command: message`, the error's name, one line per recorded step and the full stack.
  static String? _report(Map<String, dynamic> message) {
    final steps = (message['steps'] as List<dynamic>?) ?? const [];
    final stack = (message['stack'] as String?) ?? '';
    if (steps.isEmpty && stack.isEmpty) return null;
    return [
      '${message['cmd']}: ${message['error']}',
      if ((message['errorName'] as String?)?.isNotEmpty ?? false) 'error: ${message['errorName']}',
      if (steps.isNotEmpty) 'steps:\n${steps.map((s) => '  $s').join('\n')}',
      if (stack.isNotEmpty) 'stack:\n$stack',
    ].join('\n');
  }

  void _toPage(Map<String, Object?> message) {
    final web = controller.value;
    if (web == null) return;
    unawaited(web.runJavaScript('window.engine.recv(${jsonEncode(jsonEncode(message))});'));
  }

  // -----------------------------------------------------------------------------------------------------------
  // The ZKPassport bridge socket. dart:io can set the Origin header; the WebView cannot (see wsproxy.ts).
  // -----------------------------------------------------------------------------------------------------------

  Future<void> _socketCommand(Map<String, dynamic> message) async {
    final id = (message['id'] as num).toInt();
    switch (message['op']) {
      case 'connect':
        try {
          final socket = await _openBridgeSocket(message['url'] as String, config.bridgeOrigin);
          _sockets[id] = socket;
          _toPage({'type': 'ws', 'op': 'open', 'id': id});
          socket.listen(
            (data) => _toPage({'type': 'ws', 'op': 'message', 'id': id, 'data': data is String ? data : utf8.decode(data as List<int>)}),
            onError: (Object error) => _toPage({'type': 'ws', 'op': 'error', 'id': id}),
            onDone: () {
              _sockets.remove(id);
              _toPage({'type': 'ws', 'op': 'close', 'id': id, 'code': socket.closeCode ?? 1006, 'reason': socket.closeReason ?? '', 'wasClean': false});
            },
            cancelOnError: false,
          );
        } catch (error) {
          debugPrint('[engine] bridge socket failed: $error');
          _toPage({'type': 'ws', 'op': 'error', 'id': id});
          _toPage({'type': 'ws', 'op': 'close', 'id': id, 'code': 1006, 'reason': '$error', 'wasClean': false});
        }
      case 'send':
        _sockets[id]?.add(message['data'] as String);
      case 'close':
        final socket = _sockets[id];
        if (socket != null) await socket.close((message['code'] as num?)?.toInt(), message['reason'] as String?);
    }
  }

  /// The WebSocket handshake of `dart:io` writes header names in lower case, and the bridge server only reads an `Origin` header spelled that
  /// way. So the upgrade is done by hand, with the header name's case kept, and the detached socket becomes the WebSocket.
  static Future<WebSocket> _openBridgeSocket(String url, String origin) async {
    final client = HttpClient();
    try {
      final request = await client.openUrl('GET', Uri.parse(url.replaceFirst('wss://', 'https://').replaceFirst('ws://', 'http://')));
      final nonce = base64.encode(List.generate(16, (_) => Random.secure().nextInt(256)));
      request.headers
        ..set('Connection', 'Upgrade')
        ..set('Upgrade', 'websocket')
        ..set('Sec-WebSocket-Key', nonce)
        ..set('Sec-WebSocket-Version', '13')
        ..add('Origin', origin, preserveHeaderCase: true);
      final response = await request.close();
      if (response.statusCode != HttpStatus.switchingProtocols) {
        throw WebSocketException('The bridge refused the connection (HTTP ${response.statusCode}).');
      }
      return WebSocket.fromUpgradedSocket(await response.detachSocket(), serverSide: false);
    } finally {
      client.close();
    }
  }

  var _wasBackgrounded = false;

  /// After the app was in the background, the loopback server may be dead (see [LoopbackServer.ensureListening]): bind it again before
  /// the next command, since a chunk the page has not loaded yet comes from it.
  Future<void> _checkServer() async {
    _wasBackgrounded = false;
    try {
      await _server?.ensureListening();
    } catch (error) {
      debugPrint('[engine] $error');
    }
  }

  /// A phone that was in the background has stale sockets: the page is told they closed, so its bridge reconnects at once and asks the
  /// bridge to replay what the ZKPassport app sent meanwhile. The old sockets are dropped without waiting for their close handshake.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // A phone that locks its screen suspends the app and its WebView: the log says when that happened to a run.
    _lifecycle = state;
    trace('app ${state.name}');
    if (BackgroundService.instance.active) unawaited(BackgroundService.instance.logState('app ${state.name}'));
    if (state != AppLifecycleState.resumed) {
      _wasBackgrounded = true;
      return;
    }
    unawaited(_checkServer());
    for (final id in _sockets.keys.toList()) {
      final socket = _sockets.remove(id)!;
      _toPage({'type': 'ws', 'op': 'close', 'id': id, 'code': 1006, 'reason': 'app resumed', 'wasClean': false});
      unawaited(socket.close(4000, 'resumed').catchError((Object _) {}));
    }
  }

  // -----------------------------------------------------------------------------------------------------------
  // Debug control: drive the engine from the host (`curl localhost:8765/__ctl/call -d '{"cmd":...}'`).
  // -----------------------------------------------------------------------------------------------------------

  Future<Object?> _control(String name, String body) async {
    switch (name) {
      case 'call':
        final request = jsonDecode(body) as Map<String, dynamic>;
        final watch = Stopwatch()..start();
        try {
          final result = await callRaw(request['cmd'] as String, (request['args'] as Map<String, dynamic>?) ?? const {}, Duration(seconds: (request['timeoutSec'] as num?)?.toInt() ?? 900));
          return {'ok': true, 'ms': watch.elapsedMilliseconds, 'result': result};
        } catch (error) {
          return {'ok': false, 'ms': watch.elapsedMilliseconds, 'error': '$error'};
        }
      case 'logs':
        return _logs;
    }
    return {'error': 'unknown control $name'};
  }
}

/// Keeps the engine's WebView in the widget tree at the size of the screen and fully opaque, under the app's own (opaque) content. WebKit
/// treats a web view it cannot see (outside the hierarchy, tiny, nearly transparent) as a background page and throttles it: the engine's
/// worker stalled for about 29 s at a time on an iPhone while the WebView was one pixel wide at 1 % opacity.
class EngineHost extends StatelessWidget {
  const EngineHost({super.key, required this.engine, required this.child});

  final AztecEngine engine;
  final Widget child;

  @override
  Widget build(BuildContext context) => Stack(textDirection: TextDirection.ltr, children: [
        Positioned.fill(
          child: ValueListenableBuilder<WebViewController?>(
            valueListenable: engine.controller,
            builder: (context, web, _) => web == null ? const SizedBox.shrink() : ExcludeSemantics(child: IgnorePointer(child: WebViewWidget(controller: web))),
          ),
        ),
        Positioned.fill(child: child),
      ]);
}

/// The engine's WebView process ended (the system took it back), so what a command in flight was doing is lost. A new engine starts on
/// the next use; an action resumes from its last saved step.
class EngineRestarted implements Exception {
  EngineRestarted(this.reason);
  final String reason;

  @override
  String toString() => 'The Aztec engine was restarted by the system ($reason).';
}
