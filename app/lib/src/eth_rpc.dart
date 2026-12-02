import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

import 'hex.dart';

/// A JSON-RPC error answered by the node.
class RpcException implements Exception {
  RpcException(this.code, this.message);
  final int code;
  final String message;

  @override
  String toString() => 'RPC error $code: $message';
}

/// Minimal read-only Ethereum JSON-RPC client.
class EthRpc {
  EthRpc(this.url, {http.Client? client}) : _client = client ?? http.Client();

  final String url;
  final http.Client _client;
  int _id = 0;

  Future<dynamic> request(String method, List<Object?> params) async {
    final response = await _client
        .post(
          Uri.parse(url),
          headers: {'content-type': 'application/json'},
          body: jsonEncode({'jsonrpc': '2.0', 'id': ++_id, 'method': method, 'params': params}),
        )
        .timeout(const Duration(seconds: 30));
    if (response.statusCode != 200) {
      throw http.ClientException('RPC $method failed (${response.statusCode}): ${response.body}', Uri.parse(url));
    }
    final body = jsonDecode(response.body) as Map<String, dynamic>;
    final error = body['error'];
    if (error is Map) throw RpcException((error['code'] as num?)?.toInt() ?? 0, '${error['message']}');
    return body['result'];
  }

  /// `eth_call` at the latest block; returns the raw return data.
  Future<Uint8List> call(String to, Uint8List data) async {
    final result = await request('eth_call', [
      {'to': to, 'data': '0x${toHex(data)}'},
      'latest',
    ]);
    return fromHex(result as String);
  }

  /// The timestamp of the latest block, in seconds.
  Future<int> latestTimestamp() async {
    final block = await request('eth_getBlockByNumber', ['latest', false]) as Map<String, dynamic>;
    return int.parse((block['timestamp'] as String).substring(2), radix: 16);
  }

  /// The receipt of a mined transaction, or `null` while it is pending.
  Future<Map<String, dynamic>?> receipt(String txHash) async =>
      (await request('eth_getTransactionReceipt', [txHash])) as Map<String, dynamic>?;
}

/// ABI encoding of static arguments and decoding of 32-byte words.
class Abi {
  static Uint8List word(BigInt value) {
    final out = Uint8List(32);
    var rest = value;
    for (var i = 31; i >= 0; i--) {
      out[i] = (rest & BigInt.from(0xff)).toInt();
      rest >>= 8;
    }
    if (rest != BigInt.zero) throw ArgumentError('value does not fit in 256 bits');
    return out;
  }

  static Uint8List addressWord(String address) {
    final bytes = fromHex(address);
    if (bytes.length != 20) throw ArgumentError('not an address: $address');
    return Uint8List(32)..setRange(12, 32, bytes);
  }

  /// `selector || args`, where each arg is already one 32-byte word.
  static Uint8List calldata(String selector, List<Uint8List> words) {
    final builder = BytesBuilder()..add(fromHex(selector));
    for (final w in words) {
      builder.add(w);
    }
    return builder.toBytes();
  }

  static BigInt uintAt(Uint8List data, int wordIndex) {
    final start = wordIndex * 32;
    if (start + 32 > data.length) throw const FormatException('ABI data too short');
    var value = BigInt.zero;
    for (var i = 0; i < 32; i++) {
      value = (value << 8) | BigInt.from(data[start + i]);
    }
    return value;
  }

  static String addressAt(Uint8List data, int wordIndex) =>
      '0x${toHex(data.sublist(wordIndex * 32 + 12, wordIndex * 32 + 32))}';

  static String bytes32At(Uint8List data, int wordIndex) => '0x${toHex(data.sublist(wordIndex * 32, wordIndex * 32 + 32))}';

  /// The `bytes` whose offset word (relative to `base`) sits at `wordIndex`.
  static Uint8List bytesAt(Uint8List data, int wordIndex, {int base = 0}) {
    final offset = base + uintAt(data, wordIndex).toInt();
    final length = uintAt(data, offset ~/ 32).toInt();
    return data.sublist(offset + 32, offset + 32 + length);
  }
}
