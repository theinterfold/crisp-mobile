import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import 'package:flutter/services.dart' show rootBundle;

import '../rust/api/crisp.dart' show bbapiCall;
import '../srs.dart';

/// The HTTP server inside the app that the hidden WebView loads its page from. It does two things:
///
/// 1. Serves the engine bundle (Flutter assets under `assets/web/`).
/// 2. `POST /__bbapi`: the native proving route. The page sends the msgpack `bbapi` request body bb.js would give its WASM module,
///    the app runs it on native Barretenberg and answers with the msgpack response.
///
/// A debug build also serves `/__ctl/call`, which runs an engine command (see [onControl]); release builds do not.
class LoopbackServer {
  LoopbackServer({this.onControl, this.onTrace});

  /// Hears one line per native proving request: when it arrived, how long its body took, how long the native call took and when the answer
  /// was sent. The worker reports its own view of the same calls, so a stall can be placed in the app, in WebKit or in the whole process.
  final void Function(String line)? onTrace;
  var _bbapiCount = 0;

  /// Runs `/__ctl/<name>` of a debug build; the answer is JSON-encoded.
  final Future<Object?> Function(String name, String body)? onControl;

  HttpServer? _server;

  /// The port the WebView's origin carries. IndexedDB and OPFS belong to the origin, so a fixed port keeps the PXE across launches.
  static const preferredPort = 8765;

  int get port => _server!.port;

  static const _mime = {
    'html': 'text/html; charset=utf-8',
    'js': 'text/javascript; charset=utf-8',
    'mjs': 'text/javascript; charset=utf-8',
    'css': 'text/css; charset=utf-8',
    'wasm': 'application/wasm',
    'json': 'application/json',
    'map': 'application/json',
    'svg': 'image/svg+xml',
  };

  Future<void> start() async {
    try {
      _server = await HttpServer.bind(InternetAddress.loopbackIPv4, preferredPort);
    } on SocketException {
      // The port is taken: the engine still works, but the PXE store belongs to another origin.
      _server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    }
    _port = _server!.port;
    _server!.listen((request) => unawaited(_handle(request)));
  }

  Future<void> stop() async {
    _stopped = true;
    await _server?.close(force: true);
  }

  var _stopped = false;
  int? _port;
  Future<void>? _rebinding;

  /// Whether the server answers a request, as the WebView's fetches need it to.
  Future<bool> _answers() async {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    try {
      final request = await client.getUrl(Uri.parse('http://127.0.0.1:$_port/__health')).timeout(const Duration(seconds: 3));
      final response = await request.close().timeout(const Duration(seconds: 3));
      await response.drain<void>();
      return response.statusCode == HttpStatus.ok;
    } catch (_) {
      return false;
    } finally {
      client.close(force: true);
    }
  }

  /// iOS invalidates the sockets of a suspended app, listening ones included, and the page then cannot load a chunk of the engine it has
  /// not loaded yet ("Importing a module script failed."). Checks that the server answers and, if not, binds it again on the same port: the
  /// WebView's origin, and with it the PXE store, belong to that port, so it never moves while the engine lives.
  Future<void> ensureListening() {
    if (_stopped || _port == null) return Future.value();
    return _rebinding ??= _ensureListening().whenComplete(() => _rebinding = null);
  }

  Future<void> _ensureListening() async {
    if (await _answers()) return;
    debugPrint('[engine] the loopback server on port $_port does not answer; binding it again');
    try {
      await _server?.close(force: true);
    } catch (_) {}
    for (var attempt = 0; attempt < 10; attempt++) {
      try {
        _server = await HttpServer.bind(InternetAddress.loopbackIPv4, _port!);
        _server!.listen((request) => unawaited(_handle(request)));
        if (await _answers()) return;
      } on SocketException {
        // The old socket is still closing.
      }
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    throw StateError('The engine server could not take its port $_port back.');
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    response.headers.set('Cache-Control', 'no-store');
    try {
      final path = request.uri.path;
      if (path == '/__health') {
        response.write('ok');
      } else if (path == '/__bbapi' && request.method == 'POST') {
        await _bbapi(request);
      } else if (path.startsWith('/__ctl/') && onControl != null) {
        final body = await utf8.decoder.bind(request).join();
        final answer = await onControl!(path.substring('/__ctl/'.length), body);
        response.headers.contentType = ContentType.json;
        response.write(jsonEncode(answer));
      } else {
        await _asset(request, path == '/' ? '/index.html' : path);
      }
    } catch (error, stack) {
      response.statusCode = HttpStatus.internalServerError;
      response.write('$error\n$stack');
    } finally {
      await response.close();
    }
  }

  Future<void> _asset(HttpRequest request, String path) async {
    final response = request.response;
    final ByteData data;
    try {
      data = await rootBundle.load('assets/web$path');
    } catch (_) {
      response.statusCode = HttpStatus.notFound;
      return;
    }
    final ext = path.contains('.') ? path.substring(path.lastIndexOf('.') + 1) : '';
    response.headers.set('Content-Type', _mime[ext] ?? 'application/octet-stream');
    response.headers.contentLength = data.lengthInBytes;
    response.add(data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes));
  }

  Future<void> _bbapi(HttpRequest request) async {
    final id = ++_bbapiCount;
    final started = Stopwatch()..start();
    final builder = BytesBuilder(copy: false);
    await for (final chunk in request) {
      builder.add(chunk);
    }
    final input = builder.takeBytes();
    final name = _commandName(input);
    final bodyMs = started.elapsedMilliseconds;
    // The BN254 SRS is native state shared with the ballot prover; the engine sends none of its own.
    await Srs.ensure();
    final nativeFrom = started.elapsedMilliseconds;
    final output = await bbapiCall(input: input);
    final nativeMs = started.elapsedMilliseconds - nativeFrom;
    request.response.headers.contentType = ContentType.binary;
    request.response.headers.contentLength = output.length;
    request.response.add(output);
    onTrace?.call('dart bbapi#$id $name: ${input.length} B in (body $bodyMs ms), native $nativeMs ms, ${output.length} B out, answered');
  }

  /// The command name of a msgpack `[[name, args]]` request, read from the first bytes.
  static String _commandName(Uint8List input) {
    if (input.length < 4 || input[0] != 0x91 || input[1] != 0x92) return '?';
    final tag = input[2];
    if ((tag & 0xe0) == 0xa0) return utf8.decode(input.sublist(3, 3 + (tag & 0x1f)), allowMalformed: true);
    if (tag == 0xd9 && input.length > 4 + input[3]) return utf8.decode(input.sublist(4, 4 + input[3]), allowMalformed: true);
    return '?';
  }
}
