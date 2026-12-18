import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'src/aztec/aztec_config.dart';
import 'src/aztec/aztec_polls.dart';
import 'src/aztec/engine.dart';
import 'src/polls_page.dart';
import 'src/rust/frb_generated.dart';
import 'src/ui/theme.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  // A build with a missing or malformed deployment define (a mainnet build without its deployments, a bad testnet override; see
  // `AztecPollConfig.fromDefines`) stops here, saying what is wrong.
  try {
    kPollConfig;
  } on StateError catch (error) {
    runApp(ConfigErrorApp(error.message));
    return;
  }
  await RustLib.init();
  runApp(const CrispApp());
}

/// What a build with an incomplete network configuration shows instead of the app.
class ConfigErrorApp extends StatelessWidget {
  const ConfigErrorApp(this.message, {super.key});

  final String message;

  @override
  Widget build(BuildContext context) => MaterialApp(
        debugShowCheckedModeBanner: false,
        home: Scaffold(body: SafeArea(child: Padding(padding: const EdgeInsets.all(24), child: SingleChildScrollView(child: SelectableText(message))))),
      );
}

/// The app is one list: the polls of the poll board of the build's network (poll.theinterfold.com on mainnet, poll-testnet.theinterfold.com on testnet), each collecting its ballots privately on Aztec.
///
/// The engine's WebView is hosted above the Navigator (`MaterialApp.builder`), so it stays in the view hierarchy on every route. Hosted by
/// the list page, it left the hierarchy when a poll's page covered the list, WebKit saw a hidden page and suspended the engine's WebContent
/// process: the worker froze for 30 s at a time, a vote took 6 minutes.
class CrispApp extends StatefulWidget {
  const CrispApp({super.key});

  @override
  State<CrispApp> createState() => _CrispAppState();
}

class _CrispAppState extends State<CrispApp> {
  static final _config = kPollConfig;
  late final AztecEngine _engine = AztecEngine(_config);
  late final AztecPolls _polls = AztecPolls(config: _config, engine: _engine);

  @override
  void initState() {
    super.initState();
    // The Aztec engine (SRS check, WebView, worker, account, poll contract) starts in the background at launch, so it is ready when a
    // registration or a vote needs it. A failure is kept in `startError` and the next registration or vote starts it again.
    _polls.connect().then((_) {}, onError: (Object error) => debugPrint('[polls] the engine did not start: $error'));
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'CRISP Poll',
        debugShowCheckedModeBanner: false,
        theme: buildTheme(),
        themeMode: ThemeMode.light,
        builder: (context, navigator) => EngineHost(engine: _engine, child: navigator!),
        home: AnnotatedRegion<SystemUiOverlayStyle>(value: SystemUiOverlayStyle.dark, child: Scaffold(body: PollsPage(polls: _polls))),
      );
}
