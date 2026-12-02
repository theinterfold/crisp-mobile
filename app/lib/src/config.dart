/// Where the app votes: the Sepolia CRISP program (unproved test deployment, CRISP 0.29.0) and the
/// CRISP server that serves its rounds and relays ballots, so the voter needs no gas.
class CrispConfig {
  const CrispConfig({
    this.serverUrl = 'https://private-crisp.theinterfold.com',
    this.chainId = 11155111,
    this.interfold = '0x5611c8aa517FE57D05229Ff94eA37E88b1b8FDDB',
    this.program = '0xeCA6589a150905E7a52111b18610cb098159bc22',
    this.explorerUrl = 'https://sepolia.etherscan.io',
  });

  final String serverUrl;
  final int chainId;

  /// The Interfold coordinator (v0.20.0).
  final String interfold;

  /// `CRISPProgram`.
  final String program;
  final String explorerUrl;

  /// Reads go through the server's allowlisted JSON-RPC proxy, so the app needs no RPC key.
  String get rpcUrl => '$serverUrl/chain/rpc';

  String txUrl(String hash) => '$explorerUrl/tx/$hash';
}
