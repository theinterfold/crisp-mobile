import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

/// Native Barretenberg behind one C function: `spike_bbapi(in, in_len, &out, &out_len)` of `native/` (libbbspike).
///
/// The call blocks for the whole proof, so it runs in its own isolate. Requests are serialised: Barretenberg's `bbapi`
/// keeps global state (the Chonk accumulator, the SRS), exactly like one `bb` process.
class NativeBb {
  NativeBb._(this._worker, this._requests);

  final Isolate _worker;
  final SendPort _requests;

  static Future<NativeBb?> load() async {
    try {
      // Opens the library once on this isolate to fail early with a readable error.
      DynamicLibrary.open('libbbspike.so');
    } catch (_) {
      return null;
    }
    final ready = ReceivePort();
    final worker = await Isolate.spawn(_workerMain, ready.sendPort);
    final requests = await ready.first as SendPort;
    return NativeBb._(worker, requests);
  }

  Future<Uint8List> call(Uint8List input) async {
    final reply = ReceivePort();
    _requests.send([reply.sendPort, TransferableTypedData.fromList([input])]);
    final message = await reply.first as List<Object?>;
    reply.close();
    if (message[0] == 'ok') {
      return (message[1] as TransferableTypedData).materialize().asUint8List();
    }
    throw StateError(message[1] as String);
  }

  void dispose() => _worker.kill();
}

typedef _BbapiNative = Void Function(Pointer<Uint8>, IntPtr, Pointer<Pointer<Uint8>>, Pointer<IntPtr>);
typedef _BbapiDart = void Function(Pointer<Uint8>, int, Pointer<Pointer<Uint8>>, Pointer<IntPtr>);
typedef _FreeNative = Void Function(Pointer<Uint8>);
typedef _FreeDart = void Function(Pointer<Uint8>);

void _workerMain(SendPort ready) {
  final lib = DynamicLibrary.open('libbbspike.so');
  final bbapi = lib.lookupFunction<_BbapiNative, _BbapiDart>('spike_bbapi');
  final release = lib.lookupFunction<_FreeNative, _FreeDart>('spike_free');
  final requests = ReceivePort();
  ready.send(requests.sendPort);
  requests.listen((message) {
    final list = message as List<Object?>;
    final reply = list[0] as SendPort;
    final input = (list[1] as TransferableTypedData).materialize().asUint8List();
    final inPtr = malloc<Uint8>(input.length);
    // calloc, not malloc: with uninitialised output slots `bbapi` crashed (SIGSEGV in msgpack_encode_buffer); zeroed slots fix it.
    final outPtr = calloc<Pointer<Uint8>>();
    final outLen = calloc<IntPtr>();
    try {
      inPtr.asTypedList(input.length).setAll(0, input);
      bbapi(inPtr, input.length, outPtr, outLen);
      final out = outPtr.value;
      if (out == nullptr) {
        reply.send(['err', 'spike_bbapi returned no output']);
      } else {
        // One copy out of native memory; the page gets the bytes as the HTTP body.
        final copy = Uint8List.fromList(out.asTypedList(outLen.value));
        release(out);
        reply.send(['ok', TransferableTypedData.fromList([copy])]);
      }
    } catch (error) {
      reply.send(['err', '$error']);
    } finally {
      malloc.free(inPtr);
      calloc.free(outPtr);
      calloc.free(outLen);
    }
  });
}
