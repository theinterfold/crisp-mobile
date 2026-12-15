import 'package:app/src/aztec/param_sets.dart';
import 'package:app/src/rust/api/crisp.dart' show Preset;
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('each registered parameter set proves with its own preset', () {
    // Interfold's registry: 3 is Secure8192 (mainnet), 4 is Insecure64 (the Sepolia ciphernodes).
    expect(BfvParamSets.presetOf(3), Preset.secure8192);
    expect(BfvParamSets.presetOf(4), Preset.insecure64);
    expect(BfvParamSets.supported, [3, 4]);
  });

  test('a parameter set without circuits is refused with a reason, never mapped to another preset', () {
    for (final unknown in [0, 1, 2, 5, 255]) {
      expect(BfvParamSets.presetOf(unknown), isNull);
      expect(BfvParamSets.refusal(unknown), contains('parameter set $unknown'));
    }
    expect(BfvParamSets.refusal(3), isNull);
    expect(BfvParamSets.refusal(4), isNull);
  });
}
