import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';

import 'rust/api/crisp.dart';
import 'srs.dart';
import 'ui/format.dart';
import 'ui/theme.dart';
import 'ui/widgets.dart';

/// Proves one CRISP ballot natively (Rust core, Barretenberg 6.0.0) and reports each step. An
/// advanced tab: the voter never needs it.
class BenchPage extends StatefulWidget {
  const BenchPage({super.key});

  @override
  State<BenchPage> createState() => _BenchPageState();
}

class _BenchPageState extends State<BenchPage> {
  Preset _preset = Preset.insecure64;
  Census _census = Census.merkle;
  ProofMode _mode = ProofMode.base;
  int _runs = 2;
  bool _running = false;
  String _status = '';
  bool _failed = false;
  String? _report;
  final _clock = Stopwatch();
  Timer? _tick;

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  Future<void> _run() async {
    setState(() {
      _running = true;
      _failed = false;
      _report = null;
      _status = 'Preparing…';
    });
    _clock
      ..reset()
      ..start();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) => mounted ? setState(() {}) : null);
    try {
      final srs = await ensureSrs(onStatus: (m) => mounted ? setState(() => _status = m) : null);
      if (mounted) setState(() => _status = 'Proving… keep the app open');
      final watch = Stopwatch()..start();
      final report = await bench(preset: _preset, census: _census, mode: _mode, runs: _runs, srsPath: srs);
      final decoded = jsonDecode(report) as Map<String, dynamic>;
      decoded['device'] = {'os': Platform.operatingSystem, 'version': Platform.operatingSystemVersion};
      if (mounted) {
        setState(() {
          _report = const JsonEncoder.withIndent('  ').convert(decoded);
          _status = 'Done in ${(watch.elapsedMilliseconds / 1000).toStringAsFixed(1)} s';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _failed = true;
          _status = 'Failed: $e';
        });
      }
    } finally {
      _clock.stop();
      _tick?.cancel();
      if (mounted) setState(() => _running = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final summary = _report == null ? null : _Summary.parse(jsonDecode(_report!) as Map<String, dynamic>);
    return PageFrame(
      children: [
        const PageTitle('Benchmark', subtitle: 'Advanced: time the native prover'),
        const Text(
          'Proves one ballot on this phone with the native Rust core (Barretenberg 6.0.0). '
          'Nothing leaves the device except the one-time SRS download.',
          style: AppText.bodyMuted,
        ),
        const SizedBox(height: 20),
        _setting<Preset>('Parameter set', _preset, const [Segment(Preset.insecure64, 'insecure-64'), Segment(Preset.secure8192, 'secure-8192')],
            (v) => _preset = v, _preset == Preset.insecure64 ? 'Testnet polls' : 'Mainnet'),
        _setting<Census>('Census', _census, const [Segment(Census.merkle, 'Merkle'), Segment(Census.onchain, 'On-chain')], (v) => _census = v,
            _census == Census.merkle ? 'Polls' : 'On-chain voting power (governance)'),
        _setting<ProofMode>('Ballot', _mode, const [Segment(ProofMode.base, 'Base'), Segment(ProofMode.full, 'Base + fold')], (v) => _mode = v,
            _mode == ProofMode.base ? 'Base proofs (cast on Aztec)' : 'Base and fold proofs (cast on Ethereum)'),
        _setting<int>('Runs', _runs, const [Segment(1, '1'), Segment(2, '2'), Segment(3, '3')], (v) => _runs = v, 'The first run is cold.'),
        const SizedBox(height: 4),
        AppButton(label: _running ? 'Running…' : 'Run benchmark', icon: Icons.speed, onPressed: _running ? null : _run),
        if (_status.isNotEmpty) ...[const SizedBox(height: 16), _statusPanel()],
        if (summary != null) ...[
          const SizedBox(height: 16),
          _ResultPanel(summary: summary),
          const SizedBox(height: 12),
          AppButton(
            label: 'Copy full report',
            icon: Icons.content_copy_outlined,
            kind: ButtonKind.outline,
            onPressed: () => copyText(context, _report!, 'Copied the report'),
          ),
        ],
      ],
    );
  }

  Widget _setting<T>(String label, T value, List<Segment<T>> segments, void Function(T) set, String caption) => Padding(
        padding: const EdgeInsets.only(bottom: 16),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(label, style: AppText.section),
          const SizedBox(height: 8),
          Segmented<T>(label: label, value: value, segments: segments, enabled: !_running, onChanged: (v) => setState(() => set(v))),
          const SizedBox(height: 6),
          Text(caption, style: AppText.meta),
        ]),
      );

  Widget _statusPanel() {
    if (_failed) {
      return Panel(
        border: AppColors.negative,
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Icon(Icons.error_outline, size: 20, color: AppColors.negative),
          const SizedBox(width: 10),
          Expanded(child: Text(_status, style: AppText.body)),
        ]),
      );
    }
    return Panel(
      child: Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
        if (_running)
          const Spinner(size: 20)
        else
          const Icon(Icons.check_circle, size: 20, color: AppColors.green),
        const SizedBox(width: 12),
        Expanded(child: Semantics(liveRegion: true, child: Text(_status, style: AppText.body))),
        if (_running) Text(formatClock(_clock.elapsed), style: AppText.mono.copyWith(color: AppColors.muted)),
      ]),
    );
  }
}

/// The numbers of a benchmark report, ready for a table: one column per run.
class _Summary {
  _Summary({required this.title, required this.srsLoad, required this.runs, required this.rows, required this.peakMemory});

  final String title;
  final String srsLoad;
  final List<String> runs;
  final List<(String, List<String>)> rows;
  final String? peakMemory;

  static String _s(num ms) => ms >= 1000 ? '${(ms / 1000).toStringAsFixed(1)} s' : '${ms.round()} ms';

  factory _Summary.parse(Map<String, dynamic> r) {
    final results = (r['results'] as List).cast<Map<String, dynamic>>();
    final runs = [for (final run in results) 'Run ${run['run']}${run['cold'] == true ? ' (cold)' : ''}'];
    final rows = <(String, List<String>)>[
      ('Prepare', [for (final run in results) _s(run['prepare_ms'])]),
    ];
    for (final circuit in ['encryption', 'ballot', 'fold']) {
      final steps = [for (final run in results) run['steps'] as Map<String, dynamic>];
      if (steps.every((s) => s['prove_${circuit}_ms'] == null || s['prove_${circuit}_ms'] == 0)) continue;
      final name = '${circuit[0].toUpperCase()}${circuit.substring(1)}';
      rows.add(('$name witness', [for (final s in steps) _s(s['witness_${circuit}_ms'])]));
      rows.add(('$name prove', [for (final s in steps) _s(s['prove_${circuit}_ms'])]));
    }
    rows.add(('Total', [for (final run in results) _s(run['total_ms'])]));
    final rss = r['peak_rss_bytes'];
    return _Summary(
      title: '${r['preset']} · ${r['census']} · ${r['mode']} · ${r['threads']} threads',
      srsLoad: _s(r['srs_init_ms']),
      runs: runs,
      rows: rows,
      peakMemory: rss is num && rss > 0 ? '${(rss / (1 << 30)).toStringAsFixed(2)} GiB' : null,
    );
  }
}

class _ResultPanel extends StatelessWidget {
  const _ResultPanel({required this.summary});

  final _Summary summary;

  @override
  Widget build(BuildContext context) => Panel(
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Semantics(header: true, child: const Text('Results', style: AppText.panel)),
          const SizedBox(height: 4),
          Text(summary.title, style: AppText.monoMeta),
          const SizedBox(height: 12),
          Table(
            columnWidths: {0: const FlexColumnWidth(2), for (var i = 1; i <= summary.runs.length; i++) i: const FlexColumnWidth(1.3)},
            defaultVerticalAlignment: TableCellVerticalAlignment.middle,
            border: const TableBorder(horizontalInside: BorderSide(color: AppColors.stroke), top: BorderSide(color: AppColors.stroke), bottom: BorderSide(color: AppColors.stroke)),
            children: [
              TableRow(children: [
                const _Cell('Step', header: true),
                for (final run in summary.runs) _Cell(run, header: true, end: true),
              ]),
              for (final (name, values) in summary.rows)
                TableRow(children: [
                  _Cell(name, bold: name == 'Total'),
                  for (final v in values) _Cell(v, mono: true, end: true, bold: name == 'Total'),
                ]),
            ],
          ),
          const SizedBox(height: 8),
          FactRow('SRS load', summary.srsLoad, mono: true),
          if (summary.peakMemory != null) FactRow('Peak memory', summary.peakMemory!, mono: true),
        ]),
      );
}

class _Cell extends StatelessWidget {
  const _Cell(this.text, {this.header = false, this.mono = false, this.end = false, this.bold = false});

  final String text;
  final bool header;
  final bool mono;
  final bool end;
  final bool bold;

  @override
  Widget build(BuildContext context) {
    final style = header ? AppText.meta : (mono ? AppText.mono.copyWith(fontSize: 12) : AppText.body);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 2),
      child: Text(text, textAlign: end ? TextAlign.end : TextAlign.start, style: bold ? style.copyWith(fontWeight: FontWeight.w600) : style),
    );
  }
}
