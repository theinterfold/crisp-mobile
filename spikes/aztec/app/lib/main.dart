import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:webview_flutter/webview_flutter.dart';
import 'package:webview_flutter_android/webview_flutter_android.dart';

import 'native_bb.dart';
import 'server.dart';

/// Hosts the Aztec web bundle in a WebView and bridges it to Dart.
///
/// Dart -> JS: `window.spike.run(json)`. JS -> Dart: `SpikeChannel.postMessage(json)` (results, phases, console lines).
/// A test driver on the Mac reaches the same bridge over HTTP (`adb forward tcp:8765 tcp:8765`, then `/__ctl/run`).
Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const SpikeApp());
}

class SpikeApp extends StatefulWidget {
  const SpikeApp({super.key});

  @override
  State<SpikeApp> createState() => _SpikeAppState();
}

class _SpikeAppState extends State<SpikeApp> {
  late final WebViewController _controller;
  final _logs = <String>[];
  final _pending = <int, Completer<Map<String, Object?>>>{};
  Completer<Map<String, Object?>> _ready = Completer();
  var _nextId = 1;
  var _started = false;
  NativeBb? _native;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  Future<void> _start() async {
    _native = await NativeBb.load();
    debugPrint('[spike] native bb: ${_native != null}');
    final server = SpikeServer(native: _native, onControl: _control);
    await server.start();

    final controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..addJavaScriptChannel('SpikeChannel', onMessageReceived: (m) => _fromPage(m.message));
    final platform = controller.platform;
    if (platform is AndroidWebViewController) {
      await AndroidWebViewController.enableDebugging(true);
    }
    _controller = controller;
    await controller.loadRequest(Uri.parse('http://127.0.0.1:${SpikeServer.port}/index.html'));
    setState(() => _started = true);
  }

  void _fromPage(String raw) {
    final Map<String, Object?> message = jsonDecode(raw) as Map<String, Object?>;
    switch (message['type']) {
      case 'ready':
        if (!_ready.isCompleted) _ready.complete(message);
      case 'result':
        _pending.remove(message['id'])?.complete(message);
      case 'log':
        final line = '${message['level']} ${message['text']}';
        _logs.add(line);
        if (_logs.length > 5000) _logs.removeRange(0, 1000);
        debugPrint('[page] $line');
      case 'phase':
        debugPrint('[phase] ${message['name']} ${message['state']} ${message['ms'] ?? ''}');
    }
  }

  Future<Object?> _control(String name, Map<String, String> query, String body) async {
    switch (name) {
      case 'nativeSmoke':
        // msgpack [["Blake2s", {"data": h'010203'}]]: the cheapest bbapi call, no state.
        final request = Uint8List.fromList([0x91, 0x92, 0xa7, ...'Blake2s'.codeUnits, 0x81, 0xa4, ...'data'.codeUnits, 0xc4, 3, 1, 2, 3]);
        final response = await _native!.call(request);
        return {'bytes': response.length, 'hex': response.map((b) => b.toRadixString(16).padLeft(2, '0')).join()};
      case 'state':
        return {'native': _native != null, 'ready': _ready.isCompleted, 'logCount': _logs.length};
      case 'ready':
        return await _ready.future.timeout(const Duration(minutes: 2));
      case 'logs':
        final since = int.tryParse(query['since'] ?? '0') ?? 0;
        return {'next': _logs.length, 'lines': _logs.sublist(since.clamp(0, _logs.length))};
      case 'reload':
        _ready = Completer();
        await _controller.reload();
        return await _ready.future.timeout(const Duration(minutes: 2));
      case 'eval':
        return (await _controller.runJavaScriptReturningResult(body)).toString();
      case 'run':
        final request = jsonDecode(body) as Map<String, Object?>;
        final id = _nextId++;
        final completer = Completer<Map<String, Object?>>();
        _pending[id] = completer;
        await _ready.future;
        final payload = jsonEncode({'id': id, 'cmd': request['cmd'], 'args': request['args'] ?? {}});
        await _controller.runJavaScript('window.spike.run(${jsonEncode(payload)});');
        final timeout = Duration(seconds: (request['timeoutSec'] as num?)?.toInt() ?? 1200);
        return await completer.future.timeout(timeout);
    }
    return {'error': 'unknown control $name'};
  }

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.ltr,
      child: _started ? WebViewWidget(controller: _controller) : const SizedBox.shrink(),
    );
  }
}
