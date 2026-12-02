import 'dart:typed_data';

String toHex(List<int> bytes) => bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

Uint8List fromHex(String hex) {
  final digits = hex.startsWith('0x') ? hex.substring(2) : hex;
  if (digits.length.isOdd) throw FormatException('odd-length hex: $hex');
  return Uint8List.fromList([for (var i = 0; i < digits.length; i += 2) int.parse(digits.substring(i, i + 2), radix: 16)]);
}
