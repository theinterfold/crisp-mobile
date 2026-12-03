import 'package:app/src/aztec/aztec_config.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('AztecPollConfig.aztecNetwork', () {
    test('follows the L1 chain of the Aztec network', () {
      expect(const AztecPollConfig().aztecNetwork, 'aztec_testnet');
      expect(const AztecPollConfig(chainId: 1).aztecNetwork, 'aztec');
    });

    test('honours a valid explicit value and fails closed otherwise', () {
      expect(
        const AztecPollConfig(zkPassportAztecNetwork: 'aztec').aztecNetwork,
        'aztec',
      );
      expect(
        () =>
            const AztecPollConfig(zkPassportAztecNetwork: 'bogus').aztecNetwork,
        throwsStateError,
      );
      expect(
        () => const AztecPollConfig(chainId: 5).aztecNetwork,
        throwsStateError,
      );
    });
  });
}
