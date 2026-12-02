import 'package:material_ui/material_ui.dart';

import 'format.dart';
import 'theme.dart';
import 'widgets.dart';

/// Who is voting: the address of the key in this phone's keystore.
class VoterRow extends StatelessWidget {
  const VoterRow({super.key, required this.address});

  final String? address;

  @override
  Widget build(BuildContext context) {
    final a = address;
    return Panel(
      padding: const EdgeInsets.fromLTRB(16, 8, 4, 8),
      child: Row(children: [
        Container(
          width: 36,
          height: 36,
          decoration: const BoxDecoration(color: AppColors.chrome, shape: BoxShape.circle),
          child: const Icon(Icons.key_outlined, size: 18, color: AppColors.ink),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Semantics(
            label: a == null ? 'Voter address loading' : 'Voter address $a',
            excludeSemantics: true,
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Meta('Voting as'),
              if (a == null) const Padding(padding: EdgeInsets.symmetric(vertical: 4), child: Skeleton(width: 120)) else Text(shortAddress(a), style: AppText.mono.copyWith(fontSize: 14)),
            ]),
          ),
        ),
        if (a != null) CopyButton(text: a, what: 'voter address'),
      ]),
    );
  }
}
