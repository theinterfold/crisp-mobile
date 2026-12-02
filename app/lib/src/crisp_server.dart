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

/// `state/lite`: what the server tracks for a round.
class RoundState {
  RoundState(this.json);
  final Map<String, dynamic> json;

  String get id => json['id'] as String;
  String get status => json['status'] as String;
  int get voteCount => (json['vote_count'] as num).toInt();
  int get startTime => (json['start_time'] as num).toInt();

  /// The last second a ballot commitment is accepted (`end_time` of the server).
  int get endTime => (json['end_time'] as num).toInt();
  String get tokenAddress => json['token_address'] as String;
  int get numOptions => int.parse(json['num_options'].toString());
  String get requester => json['requester'] as String;
  String? get credits => json['credits'] as String?;
  List<String> get emojis => (json['emojis'] as List).cast<String>();

  /// Which ballot circuit the round needs. A server that omits the field serves a Merkle round.
  bool get isOnchainCensus {
    final mode = json['census_mode'];
    return mode != null && mode.toString().toLowerCase().contains('onchain');
  }
}

class SlotHead {
  SlotHead(this.ciphertext, this.index);
  final Uint8List ciphertext;
  final int index;
}

/// The server's view of one ballot's availability job (`voting/broadcast`, `voting/availability`).
class BroadcastStatus {
  BroadcastStatus(this.status, this.txHash, this.jobId, this.message);

  factory BroadcastStatus.fromJson(Map<String, dynamic> json) =>
      BroadcastStatus(json['status'] as String, json['tx_hash'] as String?, json['job_id'] as String?, json['message'] as String?);

  /// `pending_commitment`, `ready_for_commitment`, `pending_availability`, `success` or `failed_broadcast`.
  final String status;
  final String? txHash;
  final String? jobId;
  final String? message;
}

class InputSelection {
  InputSelection(this.status, this.reason);

  /// `not_indexed`, `selection_pending`, `selected` or `excluded`.
  final String status;
  final String? reason;
}

/// One entry of `state/all`: a round the server knows, with its tally once it has one.
class RoundListItem {
  RoundListItem(this.e3Id, this.tally, this.totalVotes, this.endTime, this.requester);

  factory RoundListItem.fromJson(Map<String, dynamic> json) => RoundListItem(
        BigInt.parse(json['round_id'].toString()),
        [for (final t in json['tally'] as List) BigInt.parse(t.toString())],
        (json['total_votes'] as num).toInt(),
        (json['end_time'] as num).toInt(),
        json['requester'] as String,
      );

  final BigInt e3Id;

  /// Empty until the round is tallied.
  final List<BigInt> tally;
  final int totalVotes;
  final int endTime;
  final String requester;
}

class RoundResult {
  RoundResult(this.tally, this.totalVotes, this.emojis);
  final List<BigInt> tally;
  final int totalVotes;
  final List<String> emojis;
}

/// Client of the CRISP server's HTTP API (the same endpoints `@crisp-e3/sdk` calls).
class CrispServer {
  CrispServer(this.baseUrl, {http.Client? client}) : _client = client ?? http.Client();

  final String baseUrl;
  final http.Client _client;

  Future<http.Response> _post(String endpoint, Object body, {Duration timeout = const Duration(seconds: 60)}) =>
      _client
          .post(Uri.parse('$baseUrl/$endpoint'), headers: {'content-type': 'application/json'}, body: jsonEncode(body))
          .timeout(timeout);

  Future<dynamic> _postJson(String endpoint, Object body) async {
    final response = await _post(endpoint, body);
    if (response.statusCode != 200) throw ServerException(endpoint, response.statusCode, response.body);

    return jsonDecode(response.body);
  }

  /// Every round the server knows (`state/all`), newest first.
  Future<List<RoundListItem>> allRounds() async {
    final list = (await _postJson('state/all', {'requesters': <String>[]})) as List;
    final rounds = [for (final json in list.cast<Map<String, dynamic>>()) RoundListItem.fromJson(json)];
    rounds.sort((a, b) => b.e3Id.compareTo(a.e3Id));
    return rounds;
  }

  /// The id of the most recent round, or `null` when there is none.
  Future<BigInt?> currentRound() async {
    final response = await _post('rounds/current', {'requesters': <String>[]});
    if (response.statusCode == 404) return null;
    if (response.statusCode != 200) throw ServerException('rounds/current', response.statusCode, response.body);

    return BigInt.parse((jsonDecode(response.body) as Map<String, dynamic>)['id'] as String);
  }

  Future<RoundState?> roundState(BigInt e3Id) async {
    final response = await _post('state/lite', {'round_id': e3Id.toString()});
    if (response.statusCode == 404) return null;
    if (response.statusCode != 200) throw ServerException('state/lite', response.statusCode, response.body);

    return RoundState(jsonDecode(response.body) as Map<String, dynamic>);
  }

  /// The committee public key bytes, or `null` while the server has none for the round.
  Future<Uint8List?> committeeKey(BigInt e3Id) async {
    final response = await _post('rounds/public-key', {'round_id': e3Id.toString(), 'pk_bytes': <int>[]});
    if (response.statusCode == 404) return null;
    if (response.statusCode != 200) throw ServerException('rounds/public-key', response.statusCode, response.body);
    final key = ((jsonDecode(response.body) as Map<String, dynamic>)['pk_bytes'] as List).cast<int>();

    return key.isEmpty ? null : Uint8List.fromList(key);
  }

  /// The census leaves (`hash(address, balance)`), as the server stores them.
  Future<List<String>> tokenHolderHashes(BigInt e3Id) async =>
      ((await _postJson('state/token-holders', {'round_id': e3Id.toString()})) as List).cast<String>();

  /// The eligible addresses of the round with their balances (lowercase address to balance).
  Future<Map<String, String>> eligibleAddresses(BigInt e3Id) async {
    final list = (await _postJson('state/eligible-addresses', {'round_id': e3Id.toString()})) as List;

    return {for (final entry in list.cast<Map<String, dynamic>>()) (entry['address'] as String).toLowerCase(): entry['balance'].toString()};
  }

  /// The end of the slot's chain of usable entries, or `null` when the slot holds nothing.
  Future<SlotHead?> previousCiphertext(BigInt e3Id, String address) async {
    final response = await _post('state/previous-ciphertext', {'round_id': e3Id.toString(), 'address': address});
    if (response.statusCode == 404) return null;
    if (response.statusCode != 200) throw ServerException('state/previous-ciphertext', response.statusCode, response.body);
    final json = jsonDecode(response.body) as Map<String, dynamic>;

    return SlotHead(Uint8List.fromList((json['ciphertext'] as List).cast<int>()), (json['index'] as num).toInt());
  }

  /// Hand the ballot to the server, which dry-runs it and sends the commitment from its own key.
  Future<BroadcastStatus> broadcast(BigInt e3Id, String encodedProof) async {
    final response = await _post('voting/broadcast', {'round_id': e3Id.toString(), 'encoded_proof': encodedProof},
        timeout: const Duration(minutes: 3));
    final body = jsonDecode(response.body);
    if (body is Map<String, dynamic> && body.containsKey('status')) {
      // 200 and 202 carry a job; a refusal (400, 429, 503) also carries a `failed_broadcast` body.
      return BroadcastStatus.fromJson(body);
    }
    throw ServerException('voting/broadcast', response.statusCode, response.body);
  }

  Future<BroadcastStatus> availability(String jobId) async {
    final response = await _client.get(Uri.parse('$baseUrl/voting/availability/${Uri.encodeComponent(jobId)}')).timeout(const Duration(seconds: 60));
    if (response.statusCode != 200 && response.statusCode != 202) {
      throw ServerException('voting/availability', response.statusCode, response.body);
    }

    return BroadcastStatus.fromJson(jsonDecode(response.body) as Map<String, dynamic>);
  }

  Future<InputSelection?> selection(
    BigInt e3Id, {
    required String slot,
    required String commitment,
    required String ciphertextHash,
    required int parentIndexPlusOne,
  }) async {
    final response = await _post('voting/selection', {
      'round_id': e3Id.toString(),
      'slot_address': slot,
      'encrypted_vote_commitment': commitment,
      'encrypted_vote_hash': ciphertextHash,
      'parent_index_plus_one': parentIndexPlusOne,
    });
    if (response.statusCode == 404) return null;
    if (response.statusCode != 200) throw ServerException('voting/selection', response.statusCode, response.body);
    final json = jsonDecode(response.body) as Map<String, dynamic>;

    return InputSelection(json['status'] as String, json['reason'] as String?);
  }

  /// The decrypted result, or `null` while the round has none.
  Future<RoundResult?> result(BigInt e3Id) async {
    final response = await _post('state/result', {'round_id': e3Id.toString()});
    if (response.statusCode == 404) return null;
    if (response.statusCode != 200) return null;
    final json = jsonDecode(response.body) as Map<String, dynamic>;

    return RoundResult(
      [for (final t in (json['tally'] as List)) BigInt.parse(t.toString())],
      (json['total_votes'] as num).toInt(),
      [json['option_1_emoji'].toString(), json['option_2_emoji'].toString()],
    );
  }
}
