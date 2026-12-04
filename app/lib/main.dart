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
  await RustLib.init();
  runApp(const CrispApp());
}

class CrispApp extends StatelessWidget {
  const CrispApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'CRISP',
        debugShowCheckedModeBanner: false,
        theme: buildTheme(),
        themeMode: ThemeMode.light,
        home: const AnnotatedRegion<SystemUiOverlayStyle>(value: SystemUiOverlayStyle.dark, child: HomePage()),
      );
}

/// The app is one list: the polls of the poll board (poll.theinterfold.com), each collecting its ballots privately on Aztec.
class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  static const _config = AztecPollConfig();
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
  Widget build(BuildContext context) => EngineHost(engine: _engine, child: Scaffold(body: PollsPage(polls: _polls)));
}
