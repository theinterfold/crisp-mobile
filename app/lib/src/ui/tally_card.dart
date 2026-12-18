import 'package:material_ui/material_ui.dart';

import 'format.dart';
import 'option_list.dart' show optionSwatches;
import 'theme.dart';
import 'widgets.dart';

/// The decrypted result, as the web shows it: one row per option, divided by hairlines: a dot, the name, a thin bar and the share.
class TallyCard extends StatelessWidget {
  const TallyCard({super.key, required this.tally, required this.mine, this.labels});

  final List<BigInt> tally;

  /// The option this phone voted for, when it knows.
  final int? mine;

  /// What each option is called; Yes and No for a two-option round, numbered otherwise, when omitted.
  final List<String>? labels;

  @override
  Widget build(BuildContext context) {
    final total = tally.fold<BigInt>(BigInt.zero, (a, b) => a + b);
    final top = tally.fold<BigInt>(BigInt.zero, (a, b) => a > b ? a : b);
    return Panel(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        CardTitle('Result', note: '$total ${total == BigInt.one ? 'vote' : 'votes'}'),
        for (var i = 0; i < tally.length; i++) ...[
          if (i > 0) const Rule(),
          _Result(
            label: labels != null && i < labels!.length ? labels![i] : optionLabel(i, tally.length),
            count: tally[i],
            fraction: total == BigInt.zero ? 0 : tally[i].toDouble() / total.toDouble(),
            color: optionSwatches[i % optionSwatches.length],
            leading: top > BigInt.zero && tally[i] == top,
            mine: mine == i,
          ),
        ],
      ]),
    );
  }
}

class _Result extends StatelessWidget {
  const _Result({required this.label, required this.count, required this.fraction, required this.color, required this.leading, required this.mine});

  final String label;
  final BigInt count;
  final double fraction;
  final Color color;
  final bool leading;
  final bool mine;

  @override
  Widget build(BuildContext context) {
    final percent = (fraction * 100).round();
    return Semantics(
      label: '$label: $count votes, $percent percent${mine ? ', your vote' : ''}',
      excludeSemantics: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Row(children: [
          Container(width: 10, height: 10, decoration: BoxDecoration(color: color, shape: BoxShape.circle)),
          const SizedBox(width: 10),
          Expanded(
            flex: 4,
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(label, style: AppText.body.copyWith(fontWeight: leading ? FontWeight.w600 : FontWeight.w400)),
              if (mine) Text('YOUR VOTE', style: AppText.badge.copyWith(color: AppColors.muted, fontSize: 10)),
            ]),
          ),
          const SizedBox(width: 12),
          Expanded(
            flex: 5,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(999),
              child: SizedBox(
                height: 6,
                child: Stack(children: [
                  const Positioned.fill(child: ColoredBox(color: AppColors.surfaceMuted)),
                  Positioned.fill(
                    child: FractionallySizedBox(alignment: Alignment.centerLeft, widthFactor: fraction.clamp(0, 1), child: ColoredBox(color: color)),
                  ),
                ]),
              ),
            ),
          ),
          const SizedBox(width: 12),
          SizedBox(width: 62, child: Text('$count · $percent%', textAlign: TextAlign.end, style: AppText.mono.copyWith(fontSize: 12))),
        ]),
      ),
    );
  }
}
