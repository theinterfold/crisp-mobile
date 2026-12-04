import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'format.dart';
import 'theme.dart';

/// The choices of the round as the web shows them: a white card with a radio and a colour swatch, the selected one on a soft green fill
/// with a green outline.
class OptionList extends StatelessWidget {
  const OptionList({super.key, required this.count, required this.selected, required this.onSelected, required this.enabled, this.labels});

  final int count;
  final int? selected;
  final ValueChanged<int> onSelected;
  final bool enabled;

  /// What each option is called; Yes and No for a two-option round, numbered otherwise, when omitted.
  final List<String>? labels;

  @override
  Widget build(BuildContext context) => Column(children: [
        for (var i = 0; i < count; i++) ...[
          if (i > 0) const SizedBox(height: 10),
          OptionCard(
            swatch: optionSwatches[i % optionSwatches.length],
            label: labels != null && i < labels!.length ? labels![i] : optionLabel(i, count),
            selected: selected == i,
            enabled: enabled,
            onTap: () {
              HapticFeedback.selectionClick();
              onSelected(i);
            },
          ),
        ],
      ]);
}

/// The colour of each option's swatch, the same order as the web's.
const optionSwatches = [Color(0xFF8FA58F), Color(0xFFC98E7E), Color(0xFF8CA0B8), Color(0xFFC9B48A)];

class OptionCard extends StatelessWidget {
  const OptionCard({super.key, required this.label, required this.swatch, required this.selected, required this.enabled, required this.onTap});

  final String label;
  final Color swatch;
  final bool selected;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      selected: selected,
      enabled: enabled,
      label: label,
      excludeSemantics: true,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: enabled ? onTap : null,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          constraints: const BoxConstraints(minHeight: 56),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          decoration: BoxDecoration(
            color: selected ? AppColors.greenSoft : AppColors.paper,
            borderRadius: AppRadius.border,
            border: Border.all(color: selected ? AppColors.green : AppColors.stroke),
          ),
          child: Opacity(
            opacity: enabled ? 1 : 0.6,
            child: Row(children: [
              Container(
                width: 18,
                height: 18,
                alignment: Alignment.center,
                decoration: BoxDecoration(shape: BoxShape.circle, border: Border.all(color: selected ? AppColors.green : AppColors.strokeHover, width: 1.5)),
                child: selected ? Container(width: 8, height: 8, decoration: const BoxDecoration(shape: BoxShape.circle, color: AppColors.green)) : null,
              ),
              const SizedBox(width: 12),
              Container(width: 10, height: 10, decoration: BoxDecoration(color: swatch, borderRadius: BorderRadius.circular(2))),
              const SizedBox(width: 10),
              Expanded(child: Text(label, style: AppText.body.copyWith(fontSize: 15, fontWeight: FontWeight.w500))),
            ]),
          ),
        ),
      ),
    );
  }
}
