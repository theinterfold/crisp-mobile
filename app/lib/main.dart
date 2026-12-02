import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'src/aztec/aztec_config.dart';
import 'src/aztec/aztec_polls.dart';
import 'src/aztec/engine.dart';
import 'src/bench_page.dart';
import 'src/polls_page.dart';
import 'src/rust/frb_generated.dart';
import 'src/ui/theme.dart';
import 'src/vote_page.dart';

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

/// Three tabs: the CRISP round on Sepolia (vote), the Aztec polls, and the proving benchmark.
class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  static const _config = AztecPollConfig();
  late final AztecEngine _engine = AztecEngine(_config);
  late final AztecPolls _polls = AztecPolls(config: _config, engine: _engine);
  // `--dart-define=START_TAB=1` opens the Polls tab at launch (screenshots, simulator tests).
  int _tab = const int.fromEnvironment('START_TAB');

  @override
  void initState() {
    super.initState();
    // A debug build starts the engine at launch, so its control channel (`/__ctl/call`) is reachable without opening the Polls tab.
    if (kDebugMode) unawaited(_engine.ensureStarted());
  }

  /// The Polls tab starts the Aztec engine (a WebView), so it is built when first opened.
  late bool _pollsOpened = _tab == 1;

  @override
  Widget build(BuildContext context) => EngineHost(
        engine: _engine,
        child: Scaffold(
          body: IndexedStack(index: _tab, children: [
            const VotePage(),
            if (_pollsOpened) PollsPage(polls: _polls) else const SizedBox.shrink(),
            const BenchPage(),
          ]),
          bottomNavigationBar: DecoratedBox(
            decoration: const BoxDecoration(border: Border(top: BorderSide(color: AppColors.stroke))),
            child: NavigationBar(
              selectedIndex: _tab,
              onDestinationSelected: (i) => setState(() {
                _tab = i;
                if (i == 1) _pollsOpened = true;
              }),
              destinations: const [
                NavigationDestination(icon: Icon(Icons.how_to_vote_outlined), selectedIcon: Icon(Icons.how_to_vote), label: 'Vote'),
                NavigationDestination(icon: Icon(Icons.poll_outlined), selectedIcon: Icon(Icons.poll), label: 'Polls'),
                NavigationDestination(icon: Icon(Icons.speed_outlined), selectedIcon: Icon(Icons.speed), label: 'Benchmark'),
              ],
            ),
          ),
        ),
      );
}
