import 'dart:convert';

/// Whether [address] (`0x` and 40 hex digits) is acceptable as written: all lower case or all upper case (no checksum was meant), or
/// mixed case with the EIP-55 checksum right. A mixed-case address with a wrong checksum is a typo, so it is refused.
bool hasValidEthereumChecksum(String address) {
  final digits = address.substring(2);
  if (digits == digits.toLowerCase() || digits == digits.toUpperCase()) return true;
  final hash = _keccak256(ascii.encode(digits.toLowerCase()));
  for (var i = 0; i < 40; i++) {
    final char = digits[i];
    if (RegExp('[a-fA-F]').hasMatch(char)) {
      final nibble = (hash[i ~/ 2] >> (i.isEven ? 4 : 0)) & 0xf;
      if ((nibble >= 8) != (char == char.toUpperCase())) return false;
    }
  }
  return true;
}

const _roundConstants = <int>[
  0x0000000000000001, 0x0000000000008082, 0x800000000000808a, 0x8000000080008000, 0x000000000000808b, 0x0000000080000001,
  0x8000000080008081, 0x8000000000008009, 0x000000000000008a, 0x0000000000000088, 0x0000000080008009, 0x000000008000000a,
  0x000000008000808b, 0x800000000000008b, 0x8000000000008089, 0x8000000000008003, 0x8000000000008002, 0x8000000000000080,
  0x000000000000800a, 0x800000008000000a, 0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008,
];
const _rotations = <int>[1, 3, 6, 10, 15, 21, 28, 36, 45, 55, 2, 14, 27, 41, 56, 8, 25, 43, 62, 18, 39, 61, 20, 44];
const _lanes = <int>[10, 7, 11, 17, 18, 3, 5, 16, 8, 21, 24, 4, 15, 23, 19, 13, 12, 2, 20, 14, 22, 9, 6, 1];

int _rotl(int x, int n) => (x << n) | (x >>> (64 - n));

/// Keccak-256 (the Ethereum one, padding 0x01), for the checksum of an address only.
List<int> _keccak256(List<int> message) {
  const rate = 136;
  final padded = [...message, 0x01];
  while (padded.length % rate != 0) {
    padded.add(0);
  }
  padded[padded.length - 1] |= 0x80;
  final state = List<int>.filled(25, 0);
  for (var offset = 0; offset < padded.length; offset += rate) {
    for (var i = 0; i < rate ~/ 8; i++) {
      var lane = 0;
      for (var b = 7; b >= 0; b--) {
        lane = (lane << 8) | padded[offset + i * 8 + b];
      }
      state[i] ^= lane;
    }
    _permute(state);
  }
  return [
    for (var i = 0; i < 32; i++) (state[i ~/ 8] >>> (8 * (i % 8))) & 0xff,
  ];
}

void _permute(List<int> a) {
  final c = List<int>.filled(5, 0);
  for (var round = 0; round < 24; round++) {
    for (var x = 0; x < 5; x++) {
      c[x] = a[x] ^ a[x + 5] ^ a[x + 10] ^ a[x + 15] ^ a[x + 20];
    }
    for (var x = 0; x < 5; x++) {
      final d = c[(x + 4) % 5] ^ _rotl(c[(x + 1) % 5], 1);
      for (var y = 0; y < 25; y += 5) {
        a[y + x] ^= d;
      }
    }
    var current = a[1];
    for (var i = 0; i < 24; i++) {
      final j = _lanes[i];
      final next = a[j];
      a[j] = _rotl(current, _rotations[i]);
      current = next;
    }
    for (var y = 0; y < 25; y += 5) {
      final row = a.sublist(y, y + 5);
      for (var x = 0; x < 5; x++) {
        a[y + x] = row[x] ^ (~row[(x + 1) % 5] & row[(x + 2) % 5]);
      }
    }
    a[0] ^= _roundConstants[round];
  }
}
