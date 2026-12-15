import '../rust/api/crisp.dart' show Preset;

/// The BFV parameter sets of Interfold (`Interfold.paramSetRegistry`) that this app has circuits for, and the circuit preset each one is
/// proved with. A poll names its set on Ethereum; the ballot circuits, the committee key commitment and the ciphertext encoding all follow it,
/// and a ballot proved with the wrong preset is rejected by Aztec only after minutes of proving.
///
/// - `4`: `insecure-64` (degree 64), what the Sepolia ciphernodes run. A ballot proves in seconds.
/// - `3`: `secure-8192` (degree 8192, three 59-bit moduli), the production set of the mainnet Interfold. A ballot proves in about 30 s and
///   peaks at about 4 GiB of memory (`docs/run-on-phones.md`).
///
/// The staging pass and the transaction proof do not depend on the set: their circuits are fixed.
class BfvParamSets {
  BfvParamSets._();

  static const secure8192 = 3;
  static const insecure64 = 4;

  static const _presets = <int, Preset>{
    secure8192: Preset.secure8192,
    insecure64: Preset.insecure64,
  };

  /// The preset to prove a ballot of [paramSet] with, or null when this app has no circuits for it.
  static Preset? presetOf(int paramSet) => _presets[paramSet];

  /// The parameter sets this app can vote in, in ascending order.
  static List<int> get supported => (_presets.keys.toList()..sort());

  /// Why the app cannot vote in a poll of [paramSet], or null when it can.
  static String? refusal(int paramSet) {
    if (_presets.containsKey(paramSet)) return null;
    return 'The poll uses BFV parameter set $paramSet; this app has circuits for set ${supported.join(' and ')} only.';
  }
}
