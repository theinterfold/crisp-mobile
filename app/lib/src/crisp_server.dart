import 'dart:convert';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

/// A CRISP server answer that is not a success.
class ServerException implements Exception {
  ServerException(this.endpoint, this.status, this.body);
  final String endpoint;
  final int status;
  final String body;

  @override
  String toString() => 'CRISP server /$endpoint answered $status: $body';
}

class SlotHead {
  SlotHead(this.ciphertext, this.index);
  final Uint8List ciphertext;
  final int index;
}

/// Client of the CRISP server's HTTP API in Aztec mode (the same endpoints `@crisp-e3/sdk` calls) that a ballot reads: the committee key
/// and the previous ciphertext of a slot.
class CrispServer {
  CrispServer(this.baseUrl, {http.Client? client}) : _client = client ?? http.Client();

  final String baseUrl;
  final http.Client _client;

  Future<http.Response> _post(String endpoint, Object body, {Duration timeout = const Duration(seconds: 60)}) =>
      _client
          .post(Uri.parse('$baseUrl/$endpoint'), headers: {'content-type': 'application/json'}, body: jsonEncode(body))
          .timeout(timeout);

  /// The committee public key bytes, or `null` while the server has none for the round.
  Future<Uint8List?> committeeKey(BigInt e3Id) async {
    final response = await _post('rounds/public-key', {'round_id': e3Id.toString(), 'pk_bytes': <int>[]});
    if (response.statusCode == 404) return null;
    if (response.statusCode != 200) throw ServerException('rounds/public-key', response.statusCode, response.body);
    final key = ((jsonDecode(response.body) as Map<String, dynamic>)['pk_bytes'] as List).cast<int>();

    return key.isEmpty ? null : Uint8List.fromList(key);
  }

  /// The most a ciphertext can be (a secure-8192 one is 368,666 bytes); a longer answer is not one.
  static const maxCiphertextBytes = 1024 * 1024;

  /// The bytes of an input the server staged and attested, by their `keccak256`, whether or not Aztec has proven their epoch yet
  /// (`GET /availability/objects/{hash}?e3_id=`). The caller checks them against the hash; any failure (status, size, timeout, network) is
  /// `null`, because this is only one of the places the bytes may come from.
  Future<Uint8List?> stagedCiphertext(BigInt e3Id, String hash, {Duration timeout = const Duration(seconds: 30)}) async {
    try {
      final response = await _client.get(Uri.parse('$baseUrl/availability/objects/$hash?e3_id=$e3Id'), headers: {'accept': 'application/octet-stream'}).timeout(timeout);
      if (response.statusCode != 200 || response.bodyBytes.isEmpty || response.bodyBytes.length > maxCiphertextBytes) return null;
      return response.bodyBytes;
    } catch (_) {
      return null;
    }
  }

  /// The end of the slot's chain of usable entries, or `null` when the slot holds nothing.
  Future<SlotHead?> previousCiphertext(BigInt e3Id, String address) async {
    final response = await _post('state/previous-ciphertext', {'round_id': e3Id.toString(), 'address': address});
    if (response.statusCode == 404) return null;
    if (response.statusCode != 200) throw ServerException('state/previous-ciphertext', response.statusCode, response.body);
    final json = jsonDecode(response.body) as Map<String, dynamic>;

    return SlotHead(Uint8List.fromList((json['ciphertext'] as List).cast<int>()), (json['index'] as num).toInt());
  }
}
