import 'dart:io';

import 'package:app/src/aztec/aztec_config.dart';
import 'package:app/src/aztec/aztec_store.dart';
import 'package:app/src/aztec/pending_action.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const mainnetDefines = {
    'NETWORK': 'mainnet',
    'MAINNET_BOARD': '0x1111111111111111111111111111111111111111',
    'MAINNET_SERVER_URL': 'https://crisp.example.org/aztec',
    'MAINNET_ZKPASSPORT_DOMAIN': 'poll.theinterfold.com',
    'MAINNET_FEE_FPC': '0x23e66d96c5505dfecf1cb8f61414c9a6446c6d737a686a88d8734199f77f14da',
  };

  test('testnet is the default and keeps the values the app always had', () {
    final config = AztecPollConfig.fromDefines(const {});
    expect(config.network, PollNetwork.testnet);
    expect(config.board, '0x1564dA6aF49A18F0a8E394150d3f4f370F82b084');
    expect(config.chainId, 11155111);
    expect(config.paramSet, 4);
    expect(config.aztecNetwork, 'aztec_testnet');
    expect(config.allowMockDocuments, isTrue);
    expect(config.siteUrl, 'https://poll-testnet.theinterfold.com');
    expect(AztecPollConfig.fromDefines(const {'NETWORK': 'testnet'}).board, config.board);
    // Ethereum is read through the CRISP server, not a provider.
    expect(config.rpcUrl, 'https://private-crisp.theinterfold.com/aztec/chain/rpc');
    // Aztec's SponsoredFPC pays on the testnet: no fee payer of ours is passed to the engine.
    expect(config.feeFpc, isNull);
  });

  test('testnet uses a CrispFpc only when TESTNET_FEE_FPC is set', () {
    expect(AztecPollConfig.fromDefines(const {'NETWORK': 'testnet', 'TESTNET_FEE_FPC': ''}).feeFpc, isNull);
    final fpc = '0x${'AB' * 32}';
    final config = AztecPollConfig.fromDefines({'NETWORK': 'testnet', 'TESTNET_FEE_FPC': fpc});
    expect(config.feeFpc, fpc.toLowerCase());
    expect(config.feeTicketUrl, 'https://private-crisp.theinterfold.com/aztec/voting/remote-input/fee-ticket');
    expect(config.zkPassportDomain, 'poll-testnet.theinterfold.com');
    for (final bad in ['0x1234', '0x${'0' * 64}', '0x9a4cFc4df48328c5c7212C88984BD75D8281A869']) {
      expect(
        () => AztecPollConfig.fromDefines({'NETWORK': 'testnet', 'TESTNET_FEE_FPC': bad}),
        throwsA(isA<StateError>().having((e) => e.message, 'message', contains('TESTNET_FEE_FPC is not an Aztec address'))),
      );
    }
  });

  test('testnet can point at another deployment with TESTNET_BOARD, TESTNET_SERVER_URL and TESTNET_PARAM_SET', () {
    const board = '0xB80c1240618D180E67C4658A35DEDaE143131b6b';
    final config = AztecPollConfig.fromDefines(const {
      'NETWORK': 'testnet',
      'TESTNET_BOARD': board,
      'TESTNET_SERVER_URL': 'https://private-crisp.theinterfold.com/aztec-secure/',
      'TESTNET_PARAM_SET': '3',
    });
    expect(config.network, PollNetwork.testnet);
    expect(config.board, board);
    expect(config.serverUrl, 'https://private-crisp.theinterfold.com/aztec-secure');
    expect(config.rpcUrl, 'https://private-crisp.theinterfold.com/aztec-secure/chain/rpc');
    expect(config.feeTicketUrl, 'https://private-crisp.theinterfold.com/aztec-secure/voting/remote-input/fee-ticket');
    expect(config.paramSet, 3);
    // Everything else stays the testnet's.
    expect(config.chainId, 11155111);
    expect(config.zkPassportDomain, 'poll-testnet.theinterfold.com');
    expect(config.allowMockDocuments, isTrue);
    expect(config.feeFpc, isNull);
    // Each define is independent, and an empty one is not set.
    final onlyBoard = AztecPollConfig.fromDefines(const {'NETWORK': 'testnet', 'TESTNET_BOARD': board, 'TESTNET_SERVER_URL': '', 'TESTNET_PARAM_SET': ''});
    expect(onlyBoard.board, board);
    expect(onlyBoard.serverUrl, 'https://private-crisp.theinterfold.com/aztec');
    expect(onlyBoard.paramSet, 4);
    final withFpc = AztecPollConfig.fromDefines({'NETWORK': 'testnet', 'TESTNET_BOARD': board, 'TESTNET_FEE_FPC': '0x${'ab' * 32}'});
    expect(withFpc.feeFpc, '0x${'ab' * 32}');
    expect(withFpc.board, board);
  });

  test('each testnet override works alone', () {
    const board = '0xB80c1240618D180E67C4658A35DEDaE143131b6b';
    final onlyServer = AztecPollConfig.fromDefines(const {'NETWORK': 'testnet', 'TESTNET_SERVER_URL': 'https://crisp.example.org/aztec//'});
    expect(onlyServer.serverUrl, 'https://crisp.example.org/aztec');
    expect(onlyServer.board, '0x1564dA6aF49A18F0a8E394150d3f4f370F82b084');
    expect(onlyServer.paramSet, 4);
    final onlyParamSet = AztecPollConfig.fromDefines(const {'NETWORK': 'testnet', 'TESTNET_PARAM_SET': '3'});
    expect(onlyParamSet.paramSet, 3);
    expect(onlyParamSet.serverUrl, 'https://private-crisp.theinterfold.com/aztec');
    expect(onlyParamSet.board, '0x1564dA6aF49A18F0a8E394150d3f4f370F82b084');
    // An unchecksummed board is taken in lower case, a checksummed one as written.
    expect(AztecPollConfig.fromDefines({'NETWORK': 'testnet', 'TESTNET_BOARD': board.toLowerCase()}).board, board.toLowerCase());
    expect(AztecPollConfig.fromDefines(const {'NETWORK': 'testnet', 'TESTNET_BOARD': '0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed'}).board, '0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed');
  });

  test('a poll of another parameter set is refused, naming the build\'s set and TESTNET_PARAM_SET', () {
    final testnet = AztecPollConfig.fromDefines(const {'NETWORK': 'testnet'});
    expect(testnet.paramSetRefusal(4), isNull);
    expect(testnet.paramSetRefusal(3), allOf(contains('set 3'), contains('configured for set 4'), contains('TESTNET_PARAM_SET')));
    final secure = AztecPollConfig.fromDefines(const {'NETWORK': 'testnet', 'TESTNET_PARAM_SET': '3'});
    expect(secure.paramSetRefusal(3), isNull);
    expect(secure.paramSetRefusal(4), allOf(contains('set 4'), contains('configured for set 3')));
  });

  test('a malformed testnet override is refused, naming each one', () {
    for (final bad in [
      {'TESTNET_BOARD': '0x1234'},
      {'TESTNET_BOARD': '0x${'0' * 40}'},
      {'TESTNET_BOARD': '0x${'ab' * 32}'},
      {'TESTNET_SERVER_URL': 'http://crisp.example.org/aztec'},
      {'TESTNET_SERVER_URL': 'crisp.example.org'},
      {'TESTNET_SERVER_URL': 'https://user:pw@crisp.example.org/aztec'},
      {'TESTNET_SERVER_URL': 'https://crisp.example.org/aztec?x=1'},
      {'TESTNET_SERVER_URL': 'https://crisp.example.org/aztec '},
      {'TESTNET_SERVER_URL': ' https://crisp.example.org/aztec'},
      {'TESTNET_SERVER_URL': 'https://crisp.example.org/a ztec'},
      {'TESTNET_SERVER_URL': '///'},
      {'TESTNET_BOARD': '0xB80c1240618D180E67C4658A35DEDaE143131b6B'},
      {'TESTNET_BOARD': '0xB80C1240618D180E67C4658A35DEDAE143131B6B'},
      {'TESTNET_PARAM_SET': '5'},
      {'TESTNET_PARAM_SET': '03'},
      {'TESTNET_PARAM_SET': 'three'},
    ]) {
      final key = bad.keys.single;
      expect(
        () => AztecPollConfig.fromDefines({'NETWORK': 'testnet', ...bad}),
        throwsA(isA<StateError>().having((e) => e.message, 'message', contains('$key '))),
        reason: '$bad',
      );
    }
    expect(
      () => AztecPollConfig.fromDefines(const {'NETWORK': 'testnet', 'TESTNET_BOARD': 'x', 'TESTNET_PARAM_SET': '9'}),
      throwsA(isA<StateError>().having((e) => e.message, 'message', allOf(contains('TESTNET_BOARD'), contains('TESTNET_PARAM_SET')))),
    );
  });

  test('mainnet ignores the testnet deployment overrides', () {
    final config = AztecPollConfig.fromDefines({
      ...mainnetDefines,
      'TESTNET_BOARD': '0xB80c1240618D180E67C4658A35DEDaE143131b6b',
      'TESTNET_SERVER_URL': 'https://private-crisp.theinterfold.com/aztec-secure',
      'TESTNET_PARAM_SET': '4',
    });
    expect(config.board, mainnetDefines['MAINNET_BOARD']);
    expect(config.serverUrl, mainnetDefines['MAINNET_SERVER_URL']);
    expect(config.paramSet, 3);
    // Not even a malformed one stops a mainnet build.
    expect(AztecPollConfig.fromDefines({...mainnetDefines, 'TESTNET_BOARD': 'x'}).board, mainnetDefines['MAINNET_BOARD']);
  });

  test('mainnet ignores TESTNET_FEE_FPC and still requires its own', () {
    expect(
      () => AztecPollConfig.fromDefines({...mainnetDefines, 'MAINNET_FEE_FPC': '', 'TESTNET_FEE_FPC': '0x${'ab' * 32}'}),
      throwsA(isA<StateError>().having((e) => e.message, 'message', contains('MAINNET_FEE_FPC is not set'))),
    );
  });

  test('mainnet with both FPC defines set uses MAINNET_FEE_FPC', () {
    final config = AztecPollConfig.fromDefines({...mainnetDefines, 'TESTNET_FEE_FPC': '0x${'ab' * 32}'});
    expect(config.feeFpc, mainnetDefines['MAINNET_FEE_FPC']);
  });

  test('mainnet takes the required deployments and fixes the rest', () {
    final config = AztecPollConfig.fromDefines(mainnetDefines);
    expect(config.network, PollNetwork.mainnet);
    expect(config.isMainnet, isTrue);
    expect(config.board, mainnetDefines['MAINNET_BOARD']);
    expect(config.serverUrl, mainnetDefines['MAINNET_SERVER_URL']);
    expect(config.zkPassportDomain, 'poll.theinterfold.com');
    expect(config.chainId, 1);
    expect(config.interfold, '0x28cF63B459e6218C69EA97ea7D90541cf648c715');
    expect(config.feeFpc, mainnetDefines['MAINNET_FEE_FPC']);
    // Tickets come from the CRISP server: no separate ticket service.
    expect(config.feeTicketUrl, 'https://crisp.example.org/aztec/voting/remote-input/fee-ticket');
  });

  test('mainnet never offers mock documents and links to production', () {
    final config = AztecPollConfig.fromDefines(mainnetDefines);
    expect(config.allowMockDocuments, isFalse);
    expect(config.paramSet, 3);
    expect(config.aztecNetwork, 'aztec');
    expect(config.siteUrl, 'https://poll.theinterfold.com');
    expect(config.explorerUrl, 'https://etherscan.io');
    expect(config.aztecNodeUrl, 'https://aztec-mainnet.drpc.org');
  });

  test('optional mainnet endpoints can be overridden', () {
    final config = AztecPollConfig.fromDefines({...mainnetDefines, 'MAINNET_RPC_URL': 'https://rpc.example.org', 'MAINNET_AZTEC_NODE_URL': ''});
    expect(config.rpcUrl, 'https://rpc.example.org');
    expect(AztecPollConfig.fromDefines(mainnetDefines).rpcUrl, 'https://crisp.example.org/aztec/chain/rpc');
    expect(config.aztecNodeUrl, 'https://aztec-mainnet.drpc.org');
  });

  test('a mainnet build without a required define fails, naming each one', () {
    expect(
      () => AztecPollConfig.fromDefines(const {'NETWORK': 'mainnet'}),
      throwsA(isA<StateError>().having(
        (e) => e.message,
        'message',
        allOf(contains('MAINNET_BOARD is not set'), contains('MAINNET_SERVER_URL is not set'), contains('MAINNET_ZKPASSPORT_DOMAIN is not set'), contains('MAINNET_FEE_FPC is not set')),
      )),
    );
    expect(
      () => AztecPollConfig.fromDefines({...mainnetDefines, 'MAINNET_FEE_FPC': '0x1234'}),
      throwsA(isA<StateError>().having((e) => e.message, 'message', contains('MAINNET_FEE_FPC is not an Aztec address'))),
    );
    expect(
      () => AztecPollConfig.fromDefines({...mainnetDefines, 'MAINNET_BOARD': ''}),
      throwsA(isA<StateError>().having((e) => e.message, 'message', allOf(contains('MAINNET_BOARD'), isNot(contains('MAINNET_SERVER_URL'))))),
    );
  });

  test('an unknown network is refused', () {
    expect(() => AztecPollConfig.fromDefines(const {'NETWORK': 'mainet'}), throwsA(isA<StateError>()));
  });

  test('this build serves the network its dart-defines name', () {
    expect(kPollConfig.network, kIsMainnet ? PollNetwork.mainnet : PollNetwork.testnet);
    expect(kSiteUrl, kPollConfig.siteUrl);
    expect(kPollConfig.allowMockDocuments, !kIsMainnet);
  });

  test('each network keeps its records apart; testnet keeps the places they always had', () async {
    expect(const AztecPollConfig().storageNamespace, '');
    expect(AztecPollConfig.fromDefines(mainnetDefines).storageNamespace, 'mainnet');
    expect(namespacedKey('', 'slot_key_v1_1'), 'slot_key_v1_1');
    expect(namespacedKey('mainnet', 'slot_key_v1_1'), 'mainnet_slot_key_v1_1');

    final dir = await Directory.systemTemp.createTemp('crisp-network-test');
    addTearDown(() => dir.delete(recursive: true));
    final testnet = PollMemoryStore(directory: () async => dir);
    final mainnet = PollMemoryStore(directory: () async => dir, namespace: 'mainnet');
    await testnet.update(BigInt.one, (memory) => memory.stagingUsed = 7);
    expect((await mainnet.read(BigInt.one)).stagingUsed, 0);
    expect((await testnet.read(BigInt.one)).stagingUsed, 7);
    expect(File('${dir.path}/aztec-polls.json').existsSync(), isTrue);
    expect(File('${dir.path}/mainnet/aztec-polls.json').existsSync(), isFalse);
    await mainnet.update(BigInt.one, (memory) => memory.stagingUsed = 2);
    expect(File('${dir.path}/mainnet/aztec-polls.json').existsSync(), isTrue);
    expect((await testnet.read(BigInt.one)).stagingUsed, 7);

    final pendingTestnet = PendingActionStore(directory: () async => dir);
    final pendingMainnet = PendingActionStore(directory: () async => dir, namespace: 'mainnet');
    await pendingTestnet.write(PendingAction(kind: PendingKind.vote, key: '7'));
    expect(await pendingTestnet.read('7'), isNotNull);
    expect(await pendingMainnet.read('7'), isNull);
    expect(await pendingMainnet.all(), isEmpty);
    expect(File('${dir.path}/aztec-pending.json').existsSync(), isTrue);
  });
}
