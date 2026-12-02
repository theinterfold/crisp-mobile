import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'src/bench_page.dart';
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

/// Two tabs: the CRISP round (vote) and the proving benchmark.
class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  int _tab = 0;

  @override
  Widget build(BuildContext context) => Scaffold(
        body: IndexedStack(index: _tab, children: const [VotePage(), BenchPage()]),
        bottomNavigationBar: DecoratedBox(
          decoration: const BoxDecoration(border: Border(top: BorderSide(color: AppColors.stroke))),
          child: NavigationBar(
            selectedIndex: _tab,
            onDestinationSelected: (i) => setState(() => _tab = i),
            destinations: const [
              NavigationDestination(icon: Icon(Icons.how_to_vote_outlined), selectedIcon: Icon(Icons.how_to_vote), label: 'Vote'),
              NavigationDestination(icon: Icon(Icons.speed_outlined), selectedIcon: Icon(Icons.speed), label: 'Benchmark'),
            ],
          ),
        ),
      );
}
