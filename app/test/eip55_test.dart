import 'package:app/src/aztec/eip55.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the EIP-55 checksum is checked unless the address is all lower case', () {
    // The EIP-55 test vectors.
    for (final good in [
      '0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed',
      '0xfB6916095ca1df60bB79Ce92cE3Ea74c37c5d359',
      '0xdbF03B407c01E7cD3CBea99509d93f8DDDC8C6FB',
      '0xD1220A0cf47c7B9Be7A2E6BA89F429762e7b9aDb',
    ]) {
      expect(hasValidEthereumChecksum(good), isTrue, reason: good);
      expect(hasValidEthereumChecksum(good.toLowerCase()), isTrue);
      expect(hasValidEthereumChecksum('0x${good.substring(2).toUpperCase()}'), isFalse, reason: 'all upper case is not the checksum of $good');
    }
    // An all-upper-case address is valid only when that is its checksum (an EIP-55 vector).
    expect(hasValidEthereumChecksum('0x52908400098527886E0F7030069857D2E4169EE7'), isTrue);
    expect(hasValidEthereumChecksum('0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAeD'), isFalse);
    expect(hasValidEthereumChecksum('0x5AAeb6053F3E94C9b9A09f33669435E7Ef1BeAed'), isFalse);
  });
}
