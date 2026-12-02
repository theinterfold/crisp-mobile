import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:path_provider/path_provider.dart';

import '../hex.dart';
import '../rust/api/crisp.dart';

/// The secrets of the Aztec account: three field elements (hex), kept in the OS keystore. The account is initializerless, so nothing is
/// deployed and nothing is paid; the keys only fix the address a registration's ZKPassport proof is bound to.
class AztecAccountKeys {
  const AztecAccountKeys({required this.secret, required this.salt, required this.signingKey});

  factory AztecAccountKeys.fromJson(Map<String, dynamic> json) =>
      AztecAccountKeys(secret: json['secret'] as String, salt: json['salt'] as String, signingKey: json['signingKey'] as String);

  final String secret;
  final String salt;
  final String signingKey;

  Map<String, dynamic> toJson() => {'secret': secret, 'salt': salt, 'signingKey': signingKey};
}

class AztecSecrets {
  AztecSecrets({FlutterSecureStorage? storage}) : _storage = storage ?? const FlutterSecureStorage();

  static const _account = 'aztec_account_v1';
  final FlutterSecureStorage _storage;

  Future<AztecAccountKeys?> account() async {
    final stored = await _storage.read(key: _account);
    return stored == null ? null : AztecAccountKeys.fromJson(jsonDecode(stored) as Map<String, dynamic>);
  }

  Future<void> saveAccount(AztecAccountKeys keys) => _storage.write(key: _account, value: jsonEncode(keys.toJson()));

  /// The poll's slot: an EVM key made for one poll and kept in the keystore. It is registered in the poll's census (never linked to the
  /// Aztec account or the document) and signs the ballot. Lose the key and the registration cannot vote.
  Future<SlotKey?> slotKey(BigInt e3Id) async {
    final stored = await _storage.read(key: 'slot_key_v1_$e3Id');
    if (stored == null) return null;
    final bytes = fromHex(stored);
    return SlotKey(bytes, await voterAddress(privateKey: bytes));
  }

  /// Makes and stores the poll's key before anything is registered with it, so a crash cannot orphan a registration.
  Future<SlotKey> slotKeyOrCreate(BigInt e3Id) async {
    final existing = await slotKey(e3Id);
    if (existing != null) return existing;
    final key = await generateVoterKey();
    await _storage.write(key: 'slot_key_v1_$e3Id', value: toHex(key.privateKey));
    return SlotKey(key.privateKey, key.address);
  }
}

class SlotKey {
  SlotKey(this.privateKey, this.address);
  final Uint8List privateKey;

  /// `0x` + 40 lowercase hex digits.
  final String address;

  String get privateKeyHex => '0x${toHex(privateKey)}';
}

/// What this phone remembers about its part of a poll. Never the option chosen on a server: only here, so the app can say "you voted".
class PollMemory {
  PollMemory({this.registrationTx, this.registeredAt, this.voteTx, this.votedAt, this.option, this.stagingUsed = 0, Map<String, String>? ciphertexts})
      : ciphertexts = ciphertexts ?? {};

  factory PollMemory.fromJson(Map<String, dynamic> json) => PollMemory(
        registrationTx: json['registration_tx'] as String?,
        registeredAt: json['registered_at'] as int?,
        voteTx: json['vote_tx'] as String?,
        votedAt: json['voted_at'] as int?,
        option: json['option'] as int?,
        stagingUsed: json['staging_used'] as int? ?? 0,
        ciphertexts: (json['ciphertexts'] as Map<String, dynamic>? ?? {}).cast<String, String>(),
      );

  String? registrationTx;
  int? registeredAt;
  String? voteTx;
  int? votedAt;
  int? option;

  /// Staging passes this phone has taken for the poll. Each pass is accepted once by the server under its counter, so the counter is
  /// consumed before staging: a refused or lost staging used its counter.
  int stagingUsed;

  /// The ciphertexts this phone staged, by `keccak256`, so a re-vote extends the slot's head straight away.
  final Map<String, String> ciphertexts;

  Map<String, dynamic> toJson() => {
        'registration_tx': registrationTx,
        'registered_at': registeredAt,
        'vote_tx': voteTx,
        'voted_at': votedAt,
        'option': option,
        'staging_used': stagingUsed,
        'ciphertexts': ciphertexts,
      };
}

/// One JSON file in the app's private storage: [PollMemory] of every poll, by e3 id.
class PollMemoryStore {
  Future<File> _file() async {
    final dir = await getApplicationSupportDirectory();
    return File('${dir.path}/aztec-polls.json');
  }

  Future<Map<String, dynamic>> _readAll() async {
    final file = await _file();
    if (!await file.exists()) return {};
    return jsonDecode(await file.readAsString()) as Map<String, dynamic>;
  }

  Future<PollMemory> read(BigInt e3Id) async {
    final json = (await _readAll())['$e3Id'];
    return json == null ? PollMemory() : PollMemory.fromJson(json as Map<String, dynamic>);
  }

  Future<void> write(BigInt e3Id, PollMemory memory) async {
    final all = await _readAll();
    all['$e3Id'] = memory.toJson();
    await (await _file()).writeAsString(jsonEncode(all), flush: true);
  }
}
