import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'src/aztec/aztec_config.dart';
import 'src/aztec/aztec_polls.dart';
import 'src/aztec/engine.dart';
import 'src/polls_page.dart';
import 'src/rust/frb_generated.dart';
import 'src/vote_flow.dart';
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

/// Two tabs: the CRISP round on Sepolia (vote) and the Aztec polls.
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
    // The Aztec engine (SRS check, WebView, worker, account, poll contract) starts in the background at launch, so it is ready when a
    // registration or a vote needs it. A failure is kept in `startError` and the next registration or vote starts it again.
    _startEngine();
    BallotProving.count.addListener(_onBallotProving);
  }

  void _startEngine() => _polls.connect().then((_) {}, onError: (Object error) => debugPrint('[polls] the engine did not start: $error'));

  /// The Sepolia ballot's proofs peak at about 4 GiB of the app's memory, and the idle engine (a WebView with the PXE and WASM) stays
  /// resident, so the engine is stopped while one is made and started again afterwards. Polls reads wait for it meanwhile.
  void _onBallotProving() {
    if (BallotProving.count.value > 0) {
      unawaited(_engine.pause());
    } else {
      _engine.resume();
      _startEngine();
    }
  }

  @override
  void dispose() {
    BallotProving.count.removeListener(_onBallotProving);
    super.dispose();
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
              ],
            ),
          ),
        ),
      );
}
