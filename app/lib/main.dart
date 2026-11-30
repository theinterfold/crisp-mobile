import 'dart:convert';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:path_provider/path_provider.dart';

import 'src/rust/api/crisp.dart';
import 'src/rust/frb_generated.dart';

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
        home: const BenchPage(),
      );
}

/// Proves a CRISP ballot natively (Rust core, Barretenberg 6.0.0) and reports each step.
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
  String? _report;

  /// The first (2^21 + 1) points of Aztec's SRS, downloaded once into the app's storage.
  Future<String> _srsFile() async {
    final dir = await getApplicationSupportDirectory();
    final file = File('${dir.path}/srs-g1.dat');
    const bytes = ((1 << 21) + 1) * 64;
    if (await file.exists() && await file.length() == bytes) return file.path;
    setState(() => _status = 'Downloading the SRS (128 MiB, once)…');
    final client = HttpClient();
    try {
      final request = await client.getUrl(Uri.parse('https://crs.aztec.network/g1.dat'));
      request.headers.set(HttpHeaders.rangeHeader, 'bytes=0-${bytes - 1}');
      final response = await request.close();
      if (response.statusCode != 206 && response.statusCode != 200) {
        throw HttpException('SRS download failed: HTTP ${response.statusCode}');
      }
      final partial = File('${file.path}.part');
      final sink = partial.openWrite();
      var received = 0;
      await for (final chunk in response) {
        received += chunk.length;
        if (received > bytes) {
          sink.add(chunk.sublist(0, chunk.length - (received - bytes)));
          break;
        }
        sink.add(chunk);
      }
      await sink.close();
      if (await partial.length() != bytes) {
        await partial.delete();
        throw const HttpException('SRS download incomplete; run again');
      }
      await partial.rename(file.path);
    } finally {
      client.close();
    }
    return file.path;
  }

  Future<void> _run() async {
    setState(() {
      _running = true;
      _report = null;
    });
    try {
      final srs = await _srsFile();
      setState(() => _status = 'Proving… keep the app open');
      final watch = Stopwatch()..start();
      final report = await bench(preset: _preset, census: _census, mode: _mode, runs: _runs, srsPath: srs);
      final decoded = jsonDecode(report) as Map<String, dynamic>;
      decoded['device'] = {'os': Platform.operatingSystem, 'version': Platform.operatingSystemVersion};
      setState(() {
        _report = const JsonEncoder.withIndent('  ').convert(decoded);
        _status = 'Done in ${(watch.elapsedMilliseconds / 1000).toStringAsFixed(1)} s';
      });
    } catch (e) {
      setState(() => _status = 'Failed: $e');
    } finally {
      setState(() => _running = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final summary = _report == null ? null : _summarize(jsonDecode(_report!) as Map<String, dynamic>);
    return Scaffold(
      appBar: AppBar(title: const Text('CRISP native proving')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text('Proves one ballot on this phone with the native Rust core (Barretenberg 6.0.0). '
              'Nothing leaves the device except the one-time SRS download.'),
          const SizedBox(height: 12),
          _choice<Preset>('Parameter set', _preset, {
            Preset.insecure64: 'insecure-64 (testnet polls)',
            Preset.secure8192: 'secure-8192 (mainnet)',
          }, (v) => _preset = v),
          _choice<Census>('Census', _census, {
            Census.merkle: 'Merkle (polls)',
            Census.onchain: 'On-chain voting power (governance)',
          }, (v) => _census = v),
          _choice<ProofMode>('Ballot', _mode, {
            ProofMode.base: 'Base proofs (cast on Aztec)',
            ProofMode.full: 'Base + fold (cast on Ethereum)',
          }, (v) => _mode = v),
          Row(children: [
            const Text('Runs'),
            const SizedBox(width: 12),
            DropdownButton<int>(
              value: _runs,
              items: [1, 2, 3].map((n) => DropdownMenuItem(value: n, child: Text('$n'))).toList(),
              onChanged: _running ? null : (v) => setState(() => _runs = v!),
            ),
            const Text('  (the first is cold)'),
          ]),
          const SizedBox(height: 12),
          FilledButton(onPressed: _running ? null : _run, child: Text(_running ? 'Running…' : 'Run benchmark')),
          const SizedBox(height: 12),
          if (_status.isNotEmpty) Text(_status),
          if (summary != null) ...[
            const SizedBox(height: 12),
            Text(summary, style: const TextStyle(fontFamily: 'monospace', fontSize: 13)),
            const SizedBox(height: 8),
            OutlinedButton(
              onPressed: () => Clipboard.setData(ClipboardData(text: _report!)),
              child: const Text('Copy full report'),
            ),
          ],
        ],
      ),
    );
  }

  Widget _choice<T>(String label, T value, Map<T, String> options, void Function(T) set) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: const TextStyle(fontWeight: FontWeight.w600)),
          RadioGroup<T>(
            groupValue: value,
            onChanged: (v) {
              if (!_running && v != null) setState(() => set(v));
            },
            child: Column(children: [
              for (final entry in options.entries)
                RadioListTile<T>(dense: true, title: Text(entry.value), value: entry.key, enabled: !_running),
            ]),
          ),
        ],
      );

  String _summarize(Map<String, dynamic> r) {
    String s(num ms) => ms >= 1000 ? '${(ms / 1000).toStringAsFixed(1)} s' : '${ms.round()} ms';
    final lines = <String>[
      '${r['preset']} ${r['census']} ${r['mode']}, ${r['threads']} threads',
      'SRS load ${s(r['srs_init_ms'])}',
    ];
    for (final run in (r['results'] as List).cast<Map<String, dynamic>>()) {
      final steps = run['steps'] as Map<String, dynamic>;
      final parts = <String>['prepare ${s(run['prepare_ms'])}'];
      for (final circuit in ['encryption', 'ballot', 'fold']) {
        final prove = steps['prove_${circuit}_ms'];
        if (prove == null || prove == 0) continue;
        parts.add('$circuit: witness ${s(steps['witness_${circuit}_ms'])}, vk ${s(steps['vk_${circuit}_ms'])}, prove ${s(prove)}');
      }
      lines.add('run ${run['run']}${run['cold'] == true ? ' (cold)' : ''}: total ${s(run['total_ms'])}');
      lines.addAll(parts.map((p) => '  $p'));
    }
    final rss = r['peak_rss_bytes'];
    if (rss is num && rss > 0) lines.add('peak memory ${(rss / (1 << 30)).toStringAsFixed(2)} GiB');
    return lines.join('\n');
  }
}
