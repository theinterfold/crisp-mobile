import 'eip55.dart';
import 'param_sets.dart';

/// Which network a build serves, chosen at build time with `--dart-define=NETWORK=testnet|mainnet` (default `testnet`).
enum PollNetwork { testnet, mainnet }

/// Where the poll flow runs: the poll board on Ethereum, the Aztec network the polls collect ballots on, and the CRISP server in Aztec
/// mode (it stages ciphertexts and attests their availability). The values of each network are the ones of the poll web app of that
/// network (`crisp-signal`, `VITE_NETWORK`), so both apps serve the same polls.
///
/// - The default constructor is the TESTNET: Ethereum Sepolia and the Aztec testnet, the same polls as poll-testnet.theinterfold.com.
/// - [AztecPollConfig.mainnet] is PRODUCTION: Ethereum mainnet and Aztec mainnet, the polls of poll.theinterfold.com. What is not
///   deployed yet (the board, the CRISP server, the ZKPassport domain) has no default and is required.
///
/// [kPollConfig] picks one from the build's dart-defines, and throws at launch when a mainnet build lacks a required one or a testnet override is malformed.
class AztecPollConfig {
  const AztecPollConfig({
    this.network = PollNetwork.testnet,
    this.serverUrl = 'https://private-crisp.theinterfold.com/aztec',
    this.chainId = 11155111,
    this.rpcOverride,
    this.board = '0x1564dA6aF49A18F0a8E394150d3f4f370F82b084',
    this.interfold = '0x5611c8aa517FE57D05229Ff94eA37E88b1b8FDDB',
    this.aztecNodeUrl = 'https://aztec-testnet.drpc.org',
    this.aztecExplorerUrl = 'https://testnet.aztecscan.xyz',
    this.explorerUrl = 'https://sepolia.etherscan.io',
    this.ipfsGateway = 'https://ivory-dark-lion-433.mypinata.cloud/ipfs/',
    // The domain the deployed `CrispAztec` contract was bound to, not the host of the site: it stays the one of the contract.
    this.zkPassportDomain = 'poll-testnet.theinterfold.com',
    this.returnLink = 'crispvote://passport',
    this.zkPassportAztecNetwork = 'aztec_testnet',
    // The BFV parameter set of Sepolia's ciphernodes (insecure, degree 64): the circuits the polls' ballots are proved with.
    this.paramSet = 4,
    this.allowMockDocuments = true,
    this.siteUrl = _testnetSite,
    // Optional: a CrispFpc on the Aztec testnet. Set, the engine pays through it with the CRISP server's fee tickets (as on mainnet); null,
    // Aztec's SponsoredFPC pays.
    this.feeFpc,
  });

  /// Production. [board], [serverUrl], [zkPassportDomain] and [feeFpc] are deployments that do not exist yet: they have no defaults (build it
  /// with [AztecPollConfig.fromDefines], which refuses empty ones).
  const AztecPollConfig.mainnet({
    required this.board,
    required this.serverUrl,
    required this.zkPassportDomain,
    required String this.feeFpc,
    this.rpcOverride,
    this.aztecNodeUrl = 'https://aztec-mainnet.drpc.org',
    this.aztecExplorerUrl = 'https://aztecscan.xyz',
    this.ipfsGateway = 'https://ivory-dark-lion-433.mypinata.cloud/ipfs/',
  })  : network = PollNetwork.mainnet,
        chainId = 1,
        // The mainnet Interfold, owned by the DAO's timelock proxy.
        interfold = '0x28cF63B459e6218C69EA97ea7D90541cf648c715',
        explorerUrl = 'https://etherscan.io',
        returnLink = 'crispvote://passport',
        zkPassportAztecNetwork = 'aztec',
        // secure-8192 (id 3): production ciphernodes.
        paramSet = 3,
        allowMockDocuments = false,
        siteUrl = _mainnetSite;

  /// The configuration a build's dart-defines ask for: `NETWORK` is `testnet` (the default) or `mainnet`.
  ///
  /// A testnet build may add `TESTNET_FEE_FPC` (the CrispFpc instead of the SponsoredFPC), and point at another testnet deployment with
  /// `TESTNET_BOARD` (the board), `TESTNET_SERVER_URL` (its CRISP server in Aztec mode) and `TESTNET_PARAM_SET` (one of
  /// [BfvParamSets.supported]; a poll of another set is refused). Each is optional and validated, and they are testnet only: a mainnet build
  /// ignores them. The rest of the testnet stays: the same Interfold, Aztec network, ZKPassport domain and `CrispAztec` class.
  ///
  /// A mainnet build needs `MAINNET_BOARD`, `MAINNET_SERVER_URL`, `MAINNET_ZKPASSPORT_DOMAIN` and `MAINNET_FEE_FPC` (optional:
  /// `MAINNET_RPC_URL`, `MAINNET_AZTEC_NODE_URL`, `MAINNET_AZTEC_EXPLORER_URL`, `MAINNET_IPFS_GATEWAY`).
  /// Throws a [StateError] naming everything that is missing or wrong.
  factory AztecPollConfig.fromDefines(Map<String, String> defines) {
    final network = defines['NETWORK'] ?? 'testnet';
    if (network == 'testnet') {
      final fpc = defines['TESTNET_FEE_FPC'] ?? '';
      final board = defines['TESTNET_BOARD'] ?? '';
      final rawServer = defines['TESTNET_SERVER_URL'] ?? '';
      final paramSet = defines['TESTNET_PARAM_SET'] ?? '';
      final wrong = [
        if (fpc.isNotEmpty && !_aztecAddress.hasMatch(fpc)) 'TESTNET_FEE_FPC is not an Aztec address (0x and 64 hex digits, not zero): "$fpc".',
        if (board.isNotEmpty && !_ethereumAddress.hasMatch(board)) 'TESTNET_BOARD is not an Ethereum address (0x and 40 hex digits, not zero): "$board".',
        if (board.isNotEmpty && _ethereumAddress.hasMatch(board) && !hasValidEthereumChecksum(board))
          'TESTNET_BOARD has a wrong EIP-55 checksum (write it all lower case, or copy it as checksummed): "$board".',
        if (rawServer.isNotEmpty && !_isPlainHttpsUrl(rawServer)) 'TESTNET_SERVER_URL is not an https URL without whitespace, credentials, query or fragment: "$rawServer".',
        if (paramSet.isNotEmpty && !_supportedParamSet(paramSet))
          'TESTNET_PARAM_SET must be one of ${BfvParamSets.supported.join(', ')}: "$paramSet".',
      ];
      if (wrong.isNotEmpty) throw StateError(wrong.join('\n'));
      final server = rawServer.replaceAll(RegExp(r'/+$'), '');
      const defaults = AztecPollConfig();
      if (fpc.isEmpty && board.isEmpty && server.isEmpty && paramSet.isEmpty) return defaults;
      return AztecPollConfig(
        feeFpc: fpc.isEmpty ? null : fpc.toLowerCase(),
        board: board.isEmpty ? defaults.board : board,
        serverUrl: server.isEmpty ? defaults.serverUrl : server,
        paramSet: paramSet.isEmpty ? defaults.paramSet : int.parse(paramSet),
      );
    }
    if (network != 'mainnet') throw StateError('NETWORK must be testnet or mainnet, not "$network".');
    const required = {
      'MAINNET_BOARD': 'the CrispSignalAztec board on Ethereum mainnet (its mock-documents flag must be false)',
      'MAINNET_SERVER_URL': 'the CRISP server in Aztec mode that serves mainnet rounds',
      'MAINNET_ZKPASSPORT_DOMAIN': 'the domain the mainnet CrispAztec contract on Aztec was deployed with',
      'MAINNET_FEE_FPC': "the CrispFpc deployed on Aztec mainnet, which pays voters' fees (mainnet has no SponsoredFPC, and the app never falls back to one)",
    };
    final missing = [
      for (final entry in required.entries)
        if ((defines[entry.key] ?? '').isEmpty) '  - ${entry.key} is not set: it is ${entry.value}.',
    ];
    final fpc = defines['MAINNET_FEE_FPC'] ?? '';
    if (fpc.isNotEmpty && !_aztecAddress.hasMatch(fpc)) {
      missing.add('  - MAINNET_FEE_FPC is not an Aztec address (0x and 64 hex digits, not zero): "$fpc".');
    }
    if (missing.isNotEmpty) {
      throw StateError('NETWORK=mainnet cannot run yet, the mainnet deployment is incomplete. Pass --dart-define for:\n${missing.join('\n')}');
    }
    String optional(String key, String fallback) => (defines[key] ?? '').isEmpty ? fallback : defines[key]!;
    const defaults = AztecPollConfig.mainnet(board: '', serverUrl: '', zkPassportDomain: '', feeFpc: '');
    return AztecPollConfig.mainnet(
      board: defines['MAINNET_BOARD']!,
      serverUrl: defines['MAINNET_SERVER_URL']!,
      zkPassportDomain: defines['MAINNET_ZKPASSPORT_DOMAIN']!,
      feeFpc: fpc.toLowerCase(),
      rpcOverride: (defines['MAINNET_RPC_URL'] ?? '').isEmpty ? null : defines['MAINNET_RPC_URL'],
      aztecNodeUrl: optional('MAINNET_AZTEC_NODE_URL', defaults.aztecNodeUrl),
      aztecExplorerUrl: optional('MAINNET_AZTEC_EXPLORER_URL', defaults.aztecExplorerUrl),
      ipfsGateway: optional('MAINNET_IPFS_GATEWAY', defaults.ipfsGateway),
    );
  }

  final PollNetwork network;
  bool get isMainnet => network == PollNetwork.mainnet;

  final String serverUrl;
  final int chainId;

  /// The `CrispFpc` (32-byte Aztec address) that pays voters' fees, or null where Aztec's SponsoredFPC does (the testnet without `TESTNET_FEE_FPC`: it passes none to
  /// the engine). Required on mainnet, which has no SponsoredFPC; a mainnet build never falls back to one.
  final String? feeFpc;

  /// Where the CRISP server issues fee tickets, derived from [serverUrl]: the app has no ticket service of its own and signs nothing.
  String get feeTicketUrl => '$serverUrl/voting/remote-input/fee-ticket';

  /// An endpoint to read Ethereum through instead of the CRISP server's (development only).
  final String? rpcOverride;

  /// Ethereum JSON-RPC for the board, Interfold and program reads: the CRISP server's read-only, allowlisted endpoint, so the app carries
  /// no provider key. The server answers only for the contracts of its `INDEX_CONTRACTS`: the board, the program, the Interfold, the
  /// ciphernode registry and the fee token.
  String get rpcUrl => rpcOverride ?? '$serverUrl/chain/rpc';

  /// `CrispSignalAztec`, the board that lists the polls.
  final String board;
  final String interfold;
  final String aztecNodeUrl;
  final String aztecExplorerUrl;
  final String explorerUrl;
  final String ipfsGateway;

  /// The domain the `CrispAztec` contract was deployed with. ZKPassport shows it to voters and derives the proof's identifier from it.
  final String zkPassportDomain;

  /// The Aztec network the ZKPassport proof is also bound to (`aztec_testnet` or `aztec`), or null for the account only. It must match
  /// the deployed `CrispAztec`: the one of the board above (CRISP PR #27) verifies a proof bound to the network; an older verifier commits
  /// to `user_address` alone and rejects a chain-bound proof with "param commitment mismatch".
  final String? zkPassportAztecNetwork;

  /// The network the request also binds the proof to, or null for the account only. Anything but `aztec` / `aztec_testnet` throws.
  String? get aztecNetwork {
    final explicit = zkPassportAztecNetwork;
    if (explicit == null) return null;
    if (explicit == 'aztec' || explicit == 'aztec_testnet') return explicit;
    throw StateError('zkPassportAztecNetwork must be aztec or aztec_testnet, not "$explicit".');
  }

  /// The link the ZKPassport app opens when the voter is done: it brings this app to the front.
  final String returnLink;

  /// The BFV parameter set of the network's ciphernodes: the circuits the polls' ballots are proved with. Mainnet: secure-8192, id 3. Testnet:
  /// insecure, degree 64, id 4, unless `TESTNET_PARAM_SET` names another deployment's set (3 for secure-8192).
  final int paramSet;

  /// Why a poll of [pollParamSet] cannot be voted in with this build, or null when it can: a build proves with the circuits of its own set.
  String? paramSetRefusal(int pollParamSet) => pollParamSet == paramSet
      ? null
      : 'The poll uses BFV parameter set $pollParamSet; this build is configured for set $paramSet${isMainnet ? '' : ' (a testnet build takes another with TESTNET_PARAM_SET)'}.';

  /// Whether this network's polls may accept ZKPassport mock (test) documents. Never on mainnet, whose board refuses them.
  final bool allowMockDocuments;

  /// The web app of this network, where the long copy (how it works, FAQ) lives.
  final String siteUrl;

  /// Where this network's records live on the phone, so one build never reads another network's (poll memory, pending actions, slot keys,
  /// account keys): empty for testnet, where they always were (an update keeps them), a name for mainnet.
  String get storageNamespace => isMainnet ? 'mainnet' : '';

  /// The Origin the ZKPassport bridge reports to the ZKPassport app for requests of this app: the poll's own web origin.
  String get bridgeOrigin => 'https://$zkPassportDomain';

  String aztecTxUrl(String hash) => '$aztecExplorerUrl/tx-effects/$hash';
  String l1TxUrl(String hash) => '$explorerUrl/tx/$hash';
}

final _aztecAddress = RegExp(r'^0x(?!0{64}$)[0-9a-fA-F]{64}$');
final _ethereumAddress = RegExp(r'^0x(?!0{40}$)[0-9a-fA-F]{40}$');

bool _supportedParamSet(String value) {
  final id = int.tryParse(value);
  return id != null && '$id' == value && BfvParamSets.supported.contains(id);
}

/// An `https` URL with a host and nothing a server URL cannot carry (whitespace, credentials, a query, a fragment): the app appends paths
/// to it. A path is allowed, and trailing slashes are dropped after this check, so a value of slashes alone is refused, not unset.
bool _isPlainHttpsUrl(String url) {
  if (RegExp(r'\s').hasMatch(url)) return false;
  final uri = Uri.tryParse(url);
  return uri != null && uri.scheme == 'https' && uri.host.isNotEmpty && uri.userInfo.isEmpty && !uri.hasQuery && !uri.hasFragment;
}

const _testnetSite = 'https://poll-testnet.theinterfold.com';
const _mainnetSite = 'https://poll.theinterfold.com';

/// Which network this build serves: `--dart-define=NETWORK=testnet|mainnet`, default testnet. Compile-time, so the widgets that depend on
/// it can stay `const`; [kPollConfig] holds the rest.
const kNetwork = String.fromEnvironment('NETWORK', defaultValue: 'testnet');
const kIsMainnet = kNetwork == 'mainnet';

/// The web app of the build's network, where the long copy (how it works, FAQ) lives.
const kSiteUrl = kIsMainnet ? _mainnetSite : _testnetSite;

/// The configuration of this build. Reading it first (the app does at launch, [AztecPollConfig.fromDefines]) throws a [StateError] when a
/// mainnet build lacks a required dart-define or a testnet override is malformed.
final AztecPollConfig kPollConfig = AztecPollConfig.fromDefines(const {
  'NETWORK': kNetwork,
  'TESTNET_FEE_FPC': String.fromEnvironment('TESTNET_FEE_FPC'),
  'TESTNET_BOARD': String.fromEnvironment('TESTNET_BOARD'),
  'TESTNET_SERVER_URL': String.fromEnvironment('TESTNET_SERVER_URL'),
  'TESTNET_PARAM_SET': String.fromEnvironment('TESTNET_PARAM_SET'),
  'MAINNET_BOARD': String.fromEnvironment('MAINNET_BOARD'),
  'MAINNET_SERVER_URL': String.fromEnvironment('MAINNET_SERVER_URL'),
  'MAINNET_ZKPASSPORT_DOMAIN': String.fromEnvironment('MAINNET_ZKPASSPORT_DOMAIN'),
  'MAINNET_FEE_FPC': String.fromEnvironment('MAINNET_FEE_FPC'),
  'MAINNET_RPC_URL': String.fromEnvironment('MAINNET_RPC_URL'),
  'MAINNET_AZTEC_NODE_URL': String.fromEnvironment('MAINNET_AZTEC_NODE_URL'),
  'MAINNET_AZTEC_EXPLORER_URL': String.fromEnvironment('MAINNET_AZTEC_EXPLORER_URL'),
  'MAINNET_IPFS_GATEWAY': String.fromEnvironment('MAINNET_IPFS_GATEWAY'),
});
