import 'dart:typed_data';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'rust/api/crisp.dart';

/// The voter's secp256k1 key. It is generated in the app (Rust, OS random source) and kept in the
/// OS keystore (Android Keystore, iOS Keychain). It never leaves the device: the server relays the
/// signed ballot, so the voter needs no gas and no wallet.
class VoterKeyStore {
  VoterKeyStore({FlutterSecureStorage? storage}) : _storage = storage ?? const FlutterSecureStorage();

  static const _slot = 'voter_private_key_v1';
  final FlutterSecureStorage _storage;

  /// The stored key, or a fresh one that is stored first.
  Future<VoterKey> loadOrCreate() async {
    final stored = await _storage.read(key: _slot);
    if (stored != null) {
      final bytes = _fromHex(stored);
      return VoterKey(privateKey: bytes, address: await voterAddress(privateKey: bytes));
    }
    final key = await generateVoterKey();
    await _storage.write(key: _slot, value: _toHex(key.privateKey));
    return key;
  }

  static String _toHex(Uint8List bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

  static Uint8List _fromHex(String hex) =>
      Uint8List.fromList([for (var i = 0; i < hex.length; i += 2) int.parse(hex.substring(i, i + 2), radix: 16)]);
}
