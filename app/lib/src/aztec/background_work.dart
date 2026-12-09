import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

/// How far an action is, in percent, from the step it is in and how long that step has run. The system shows this number (iOS in the
/// Live Activity of a continued processing task, Android in the notification) and iOS may expire a task whose progress looks stalled, so
/// inside a step the number keeps creeping toward the next step without ever reaching it: a step takes minutes and its length is not known.
///
/// [stepIndex] counts from 0 of [stepCount] steps; the last step is the end (100 %, never reported while the action runs).
int actionProgressPercent({required int stepIndex, required int stepCount, required Duration inStep, Duration typicalStep = const Duration(seconds: 60)}) {
  if (stepCount <= 1) return 0;
  final index = stepIndex.clamp(0, stepCount - 1);
  final width = 1 / (stepCount - 1);
  final base = index * width;
  if (index >= stepCount - 1) return 99;
  // 1 - e^(-t/typical): 63 % of the way after one typical step, 95 % after three, and never the whole way.
  final creep = 1 - exp(-inStep.inMilliseconds / typicalStep.inMilliseconds);
  return ((base + width * 0.9 * creep) * 100).floor().clamp(0, 99);
}

/// The platform side of background execution (`ios/Runner/BackgroundWork.swift`, `android/.../BackgroundWorkPlugin.kt`).
///
/// While an action (a vote, a mask, a registration) runs, the app must keep running when the user switches to another app or locks the screen:
/// iOS gets a continued processing task (iOS 26+, with a plain background task before that) and Android a foreground service with a progress
/// notification. The platform may still stop the app; each action then resumes from its last saved step (see `pending_action.dart`).
class BackgroundService {
  BackgroundService({MethodChannel? channel}) : _channel = channel ?? const MethodChannel('com.theinterfold.crisp/background_work') {
    _channel.setMethodCallHandler(_fromNative);
  }

  static final instance = BackgroundService();

  final MethodChannel _channel;

  /// Where the platform's own lines go (the engine's diagnostics, see `AztecEngine.trace`).
  void Function(String line)? trace;

  /// Called when the first action starts (`true`) and when the last one ends (`false`).
  void Function(bool active)? onActiveChanged;

  /// Called when the system takes the background time back (iOS: the task expired or the user stopped it from the Live Activity).
  VoidCallback? onExpired;

  int _active = 0;

  bool get active => _active > 0;

  Future<dynamic> _fromNative(MethodCall call) async {
    switch (call.method) {
      case 'log':
        trace?.call('bg ${call.arguments}');
      case 'expired':
        trace?.call('bg the system ended the background task (${call.arguments})');
        onExpired?.call();
    }
    return null;
  }

  Future<bool> _invoke(String method, Map<String, Object?> arguments) async {
    try {
      return (await _channel.invokeMethod<bool>(method, arguments)) ?? false;
    } on MissingPluginException {
      return false; // tests, desktop
    } catch (error) {
      trace?.call('bg $method failed: $error');
      return false;
    }
  }

  Future<void> begin({required String title, required String text, required int percent}) async {
    if (_active++ == 0) onActiveChanged?.call(true);
    final running = await _invoke('begin', {'title': title, 'text': text, 'progress': percent});
    trace?.call('bg begin "$title": ${running ? 'running' : 'not available on this platform'}');
    if (running) await logState('begin');
  }

  /// Android: what the system says about this app's right to keep running (the foreground service, the battery-optimisation exemption, Doze,
  /// the standby bucket, the process's importance), as one line in the trace. A run that froze shows here whether the phone had put the app
  /// to sleep.
  Future<void> logState(String why) async {
    try {
      final state = await _channel.invokeMethod<String>('state');
      if (state != null) trace?.call('bg state ($why): $state');
    } on MissingPluginException {
      // iOS, tests, desktop
    } catch (error) {
      trace?.call('bg state failed: $error');
    }
  }

  /// iOS: sets the engine web view's scheduling policy to "never suspend when idle" and says what it found (see `WebViewScheduling` in BackgroundWork.swift).
  Future<String> applyEnginePolicy() async {
    try {
      return (await _channel.invokeMethod<String>('applyEnginePolicy')) ?? 'no answer';
    } on MissingPluginException {
      return 'not available on this platform';
    } catch (error) {
      return 'failed: $error';
    }
  }

  /// Android: sends the app to the background like the Home button does, so the system's Back leaves a running action alive (finishing the
  /// activity would end the app's engine, and with it the foreground service and the action).
  Future<void> moveToBack() => _invoke('moveToBack', const {});

  Future<void> update({required String title, required String text, required int percent}) => _invoke('progress', {'title': title, 'text': text, 'progress': percent});

  Future<void> end({required bool success, String? text}) async {
    if (_active == 0) return;
    if (--_active > 0) return;
    onActiveChanged?.call(false);
    await _invoke('end', {'success': success, 'text': text});
    trace?.call('bg end (${success ? 'ok' : 'stopped'})');
  }
}

/// Keeps the app working from [acquire] to [release] while an action runs: the screen stays on (a phone that locks suspends the app, its
/// prover and the engine's WebView), the platform is asked to keep the app running in the background ([BackgroundService]) and shows the
/// action's progress. Holds count, so two actions never end the other's.
class ActionHold {
  ActionHold({required this.title, required this.stepCount, BackgroundService? service}) : _service = service ?? BackgroundService.instance;

  /// "Voting on your phone": what the system shows for the action.
  final String title;

  /// The number of steps of the action, the last being "done".
  final int stepCount;
  final BackgroundService _service;

  static int _screenHolds = 0;
  bool _mine = false;
  int _step = 0;
  String _text = '';
  final _stepWatch = Stopwatch();
  Timer? _creep;

  /// Advances with every [acquire], so an acquisition that a [release] overtook knows it is not the current one.
  int _epoch = 0;

  bool get held => _mine;

  Future<void> acquire(String text) async {
    if (_mine) return;
    _mine = true;
    final epoch = ++_epoch;
    _text = text;
    _step = 0;
    _stepWatch
      ..reset()
      ..start();
    // Both counts are taken before anything is awaited: a [release] that comes while the platform answers undoes exactly these.
    final firstScreenHold = _screenHolds++ == 0;
    final begun = _service.begin(title: title, text: text, percent: _percent);
    if (firstScreenHold) {
      try {
        await WakelockPlus.enable();
      } catch (error) {
        debugPrint('[polls] could not keep the screen on: $error');
      }
    }
    await begun;
    // Released (or released and acquired again) meanwhile: [release] has ended what was begun, and nothing more is published.
    if (!_mine || epoch != _epoch) return;
    // The system may expire a task whose progress stands still: a step of minutes keeps moving.
    _creep?.cancel();
    _creep = Timer.periodic(const Duration(seconds: 3), (_) => unawaited(_service.update(title: title, text: _text, percent: _percent)));
  }

  int get _percent => actionProgressPercent(stepIndex: _step, stepCount: stepCount, inStep: _stepWatch.elapsed);

  /// The action reached step [index] (of [stepCount]) and says [text].
  void step(int index, String text) {
    if (!_mine) return;
    if (index != _step) {
      _step = index;
      _stepWatch
        ..reset()
        ..start();
    }
    _text = text;
    unawaited(_service.update(title: title, text: text, percent: _percent));
  }

  /// Ends the hold. [success] says how the action ended, for the system's own record of the task.
  Future<void> release({bool success = true, String? text}) async {
    if (!_mine) return;
    _mine = false;
    _creep?.cancel();
    _creep = null;
    _stepWatch.stop();
    await _service.end(success: success, text: text);
    if (--_screenHolds == 0) {
      try {
        await WakelockPlus.disable();
      } catch (_) {}
    }
  }
}
