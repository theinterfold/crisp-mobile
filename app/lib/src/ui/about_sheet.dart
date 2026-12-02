import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../config.dart';
import 'format.dart';
import 'theme.dart';
import 'widgets.dart';

/// Opens the About sheet: the voter key, the network and what stays private.
Future<void> showAboutSheet(BuildContext context, {required String? voterAddress, required CrispConfig config}) =>
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      constraints: const BoxConstraints(maxWidth: 560),
      builder: (_) => _AboutSheet(voterAddress: voterAddress, config: config),
    );

class _AboutSheet extends StatelessWidget {
  const _AboutSheet({required this.voterAddress, required this.config});

  final String? voterAddress;
  final CrispConfig config;

  @override
  Widget build(BuildContext context) {
    final address = voterAddress;
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(20, 0, 20, 24),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Semantics(header: true, child: const Text('About CRISP', style: AppText.headline)),
        const SizedBox(height: 4),
        const Text('Private voting. Every proof is made on this phone.', style: AppText.bodyMuted),
        const SizedBox(height: 20),
        const Text('Voter', style: AppText.section),
        const SizedBox(height: 8),
        Panel(
          padding: const EdgeInsets.fromLTRB(16, 12, 4, 12),
          child: Row(children: [
            Expanded(
              child: SelectableText(address ?? 'Loading…', style: AppText.mono),
            ),
            if (address != null) CopyButton(text: address, what: 'voter address'),
          ]),
        ),
        const SizedBox(height: 6),
        const Text('The key was made on this phone and stays in its keystore. The server sends your ballot, so this address needs no ETH.', style: AppText.meta),
        const SizedBox(height: 20),
        const Text('Network', style: AppText.section),
        const SizedBox(height: 4),
        Panel(
          child: Column(children: [
            FactRow('Chain', 'Sepolia (${config.chainId})'),
            const Rule(),
            FactRow('Server', config.serverUrl.replaceFirst('https://', ''), mono: true, stacked: true),
            const Rule(),
            FactRow('Program', shortAddress(config.program), mono: true),
            const Rule(),
            FutureBuilder<PackageInfo>(
              future: PackageInfo.fromPlatform(),
              builder: (_, snap) => FactRow('Version', snap.hasData ? '${snap.data!.version} (${snap.data!.buildNumber})' : '…', mono: true),
            ),
          ]),
        ),
        const SizedBox(height: 20),
        const Text('What is private', style: AppText.section),
        const SizedBox(height: 8),
        const _Point(Icons.lock_outline, 'Your choice', 'It is encrypted on this phone. Only the committee\'s total is ever decrypted, never a single ballot.'),
        const _Point(Icons.verified_user_outlined, 'Your eligibility', 'Zero-knowledge proofs show the ballot is well formed and that you are in the census. They reveal nothing about your choice.'),
        const _Point(Icons.visibility_outlined, 'What is public', 'Your voter address and the fact that you voted are on Sepolia. Your choice is not.'),
        const SizedBox(height: 12),
        AppButton(label: 'Close', kind: ButtonKind.outline, onPressed: () => Navigator.of(context).pop()),
      ]),
    );
  }
}

class _Point extends StatelessWidget {
  const _Point(this.icon, this.title, this.text);

  final IconData icon;
  final String title;
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(icon, size: 20),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(title, style: AppText.body.copyWith(fontWeight: FontWeight.w600)),
              Text(text, style: AppText.bodyMuted),
            ]),
          ),
        ]),
      );
}
