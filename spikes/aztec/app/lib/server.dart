import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart' show rootBundle;

import 'native_bb.dart';

/// Loopback HTTP server inside the app. It does three things:
///
/// 1. Serves the Aztec web bundle (Flutter assets under `assets/web/`) with the headers that make the page cross-origin
///    isolated (COOP + COEP), which bb.js needs for SharedArrayBuffer and WASM threads. `127.0.0.1` is a secure context.
/// 2. `POST /__bbapi`: the native proving route. The page sends the msgpack `bbapi` request body, the server runs it on
///    native Barretenberg ([NativeBb]) and answers with the msgpack response.
/// 3. `/__ctl/*`: a control channel for tests, reachable with `adb forward tcp:8765 tcp:8765`.
class SpikeServer {
  SpikeServer({required this.native, required this.onControl});

  final NativeBb? native;

  /// Handles `/__ctl/<name>`; returns the JSON-encodable answer.
  final Future<Object?> Function(String name, Map<String, String> query, String body) onControl;

  HttpServer? _server;
  static const port = 8765;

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
    _server = await HttpServer.bind(InternetAddress.loopbackIPv4, port, shared: true);
    _server!.listen((request) => unawaited(_handle(request)));
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    // Same isolation headers on every response, including the worker scripts and the wasm.
    response.headers
      ..set('Cross-Origin-Opener-Policy', 'same-origin')
      ..set('Cross-Origin-Embedder-Policy', 'require-corp')
      ..set('Cross-Origin-Resource-Policy', 'same-origin')
      ..set('Cache-Control', 'no-store');
    try {
      final path = request.uri.path;
      if (path == '/__bbapi' && request.method == 'POST') {
        await _bbapi(request);
      } else if (path.startsWith('/__ctl/')) {
        final body = await utf8.decoder.bind(request).join();
        final answer = await onControl(path.substring('/__ctl/'.length), request.uri.queryParameters, body);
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
    final response = request.response;
    final bb = native;
    if (bb == null) {
      response.statusCode = HttpStatus.serviceUnavailable;
      response.write('native Barretenberg is not loaded');
      return;
    }
    final builder = BytesBuilder(copy: false);
    await for (final chunk in request) {
      builder.add(chunk);
    }
    final output = await bb.call(builder.takeBytes());
    response.headers.contentType = ContentType.binary;
    response.headers.contentLength = output.length;
    response.add(output);
  }
}
