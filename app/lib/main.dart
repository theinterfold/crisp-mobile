import 'package:material_ui/material_ui.dart';

import 'src/bench_page.dart';
import 'src/rust/frb_generated.dart';
import 'src/vote_page.dart';

Future<void> main() async {
  await RustLib.init();
  runApp(const CrispApp());
}

class CrispApp extends StatelessWidget {
  const CrispApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
        title: 'CRISP',
        theme: ThemeData(colorSchemeSeed: Colors.black, useMaterial3: true),
        home: const HomePage(),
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
        bottomNavigationBar: NavigationBar(
          selectedIndex: _tab,
          onDestinationSelected: (i) => setState(() => _tab = i),
          destinations: const [
            NavigationDestination(icon: Icon(Icons.how_to_vote_outlined), label: 'Vote'),
            NavigationDestination(icon: Icon(Icons.speed), label: 'Benchmark'),
          ],
        ),
      );
}
