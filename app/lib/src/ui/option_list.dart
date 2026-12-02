import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import 'format.dart';
import 'theme.dart';

/// The choices of the round as outlined cards: a white surface, the selected one with a dark
/// outline and a check (never a coloured fill).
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

class OptionCard extends StatelessWidget {
  const OptionCard({super.key, required this.label, required this.selected, required this.enabled, required this.onTap});

  final String label;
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
          constraints: const BoxConstraints(minHeight: 64),
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
          decoration: BoxDecoration(
            color: AppColors.paper,
            borderRadius: AppRadius.border,
            border: Border.all(color: selected ? AppColors.ink : AppColors.stroke, width: selected ? 2 : 1),
          ),
          child: Opacity(
            opacity: enabled ? 1 : 0.5,
            child: Row(children: [
              Expanded(child: Text(label, style: AppText.section)),
              AnimatedSwitcher(
                duration: const Duration(milliseconds: 150),
                child: selected
                    ? const Icon(Icons.check_circle, key: ValueKey('on'), size: 24, color: AppColors.ink)
                    : const Icon(Icons.radio_button_unchecked, key: ValueKey('off'), size: 24, color: AppColors.stroke),
              ),
            ]),
          ),
        ),
      ),
    );
  }
}
