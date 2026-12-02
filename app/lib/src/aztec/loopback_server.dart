import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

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
  LoopbackServer({this.onControl});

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
    _server!.listen((request) => unawaited(_handle(request)));
  }

  Future<void> stop() async => _server?.close(force: true);

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    response.headers.set('Cache-Control', 'no-store');
    try {
      final path = request.uri.path;
      if (path == '/__bbapi' && request.method == 'POST') {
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
    final builder = BytesBuilder(copy: false);
    await for (final chunk in request) {
      builder.add(chunk);
    }
    // The BN254 SRS is native state shared with the ballot prover; the engine sends none of its own.
    await Srs.ensure();
    final output = await bbapiCall(input: builder.takeBytes());
    request.response.headers.contentType = ContentType.binary;
    request.response.headers.contentLength = output.length;
    request.response.add(output);
  }
}
