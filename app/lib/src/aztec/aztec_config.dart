/// Where the poll flow runs: the poll board on Sepolia, the Aztec testnet the polls collect ballots on, and the CRISP server in
/// Aztec mode (it stages ciphertexts and attests their availability). The values are the ones of the poll web app
/// (`crisp-signal/app/.env`), so both apps serve the same polls.
class AztecPollConfig {
  const AztecPollConfig({
    this.serverUrl = 'https://private-crisp.theinterfold.com/aztec',
    this.chainId = 11155111,
    this.rpcUrl = 'https://ethereum-sepolia.publicnode.com',
    this.board = '0x0faB5C8fBBBb45E26bf4eedaB5Cc1a15e4223AA3',
    this.interfold = '0x5611c8aa517FE57D05229Ff94eA37E88b1b8FDDB',
    this.aztecNodeUrl = 'https://aztec-testnet.drpc.org',
    this.aztecExplorerUrl = 'https://testnet.aztecscan.xyz',
    this.explorerUrl = 'https://sepolia.etherscan.io',
    this.ipfsGateway = 'https://ivory-dark-lion-433.mypinata.cloud/ipfs/',
    this.zkPassportDomain = 'poll.theinterfold.com',
    this.returnLink = 'crispvote://passport',
    this.zkPassportAztecNetwork,
  });

  final String serverUrl;
  final int chainId;

  /// Sepolia JSON-RPC for the board, Interfold and program reads.
  final String rpcUrl;

  /// `CrispSignalAztec`, the board that lists the polls.
  final String board;
  final String interfold;
  final String aztecNodeUrl;
  final String aztecExplorerUrl;
  final String explorerUrl;
  final String ipfsGateway;

  /// The domain the `CrispAztec` contract was deployed with. ZKPassport shows it to voters and derives the proof's identifier from it.
  final String zkPassportDomain;

  /// Optional explicit Aztec network (`aztec_testnet` or `aztec`) the ZKPassport proof is bound to. Unset, it follows [chainId], the L1 of
  /// the Aztec network: see [aztecNetwork].
  final String? zkPassportAztecNetwork;

  /// The Aztec network the ZKPassport request binds the proof to, so the ZKPassport app proves against the certificate roots live in
  /// that network's registry: the explicit [zkPassportAztecNetwork], else `aztec_testnet` for L1 Sepolia and `aztec` for L1 Ethereum.
  /// Anything else throws; an unbound proof uses Ethereum mainnet's roots, which the registry on Aztec does not hold.
  String get aztecNetwork {
    final explicit = zkPassportAztecNetwork;
    if (explicit != null) {
      if (explicit == 'aztec' || explicit == 'aztec_testnet') return explicit;
      throw StateError(
        'zkPassportAztecNetwork must be aztec or aztec_testnet, not "$explicit".',
      );
    }
    return switch (chainId) {
      11155111 => 'aztec_testnet',
      1 => 'aztec',
      _ => throw StateError(
        'L1 chain $chainId has no ZKPassport Aztec network. Set zkPassportAztecNetwork.',
      ),
    };
  }

  /// The link the ZKPassport app opens when the voter is done: it brings this app to the front.
  final String returnLink;

  /// The BFV parameter set of Sepolia's ciphernodes (insecure, degree 64): the circuits the polls' ballots are proved with.
  static const paramSet = 4;

  /// The Origin the ZKPassport bridge reports to the ZKPassport app for requests of this app: the poll's own web origin.
  String get bridgeOrigin => 'https://$zkPassportDomain';

  String aztecTxUrl(String hash) => '$aztecExplorerUrl/tx-effects/$hash';
  String sepoliaTxUrl(String hash) => '$explorerUrl/tx/$hash';
}
