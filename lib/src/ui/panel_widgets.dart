import 'package:flutter/material.dart';

import 'theme.dart';

class PanelHeader extends StatelessWidget {
  const PanelHeader({
    super.key,
    required this.title,
    this.subtitle,
    this.trailing = const [],
  });

  final String title;
  final String? subtitle;
  final List<Widget> trailing;

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 8, 6),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: text.titleSmall?.copyWith(fontWeight: FontWeight.w600),
                ),
                if (subtitle != null)
                  Text(
                    subtitle!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: text.bodySmall?.copyWith(color: AppColors.textMuted),
                  ),
              ],
            ),
          ),
          ...trailing,
        ],
      ),
    );
  }
}

/// Slider with a label on the left and the current value on the right.
/// Double-tapping the label resets to [resetValue] when given.
class LabeledSlider extends StatelessWidget {
  const LabeledSlider({
    super.key,
    required this.label,
    required this.valueText,
    required this.value,
    required this.min,
    required this.max,
    required this.onChanged,
    required this.onChangeEnd,
    this.resetValue,
    this.tooltip,
  });

  final String label;
  final String valueText;
  final double value;
  final double min;
  final double max;
  final ValueChanged<double> onChanged;
  final ValueChanged<double> onChangeEnd;
  final double? resetValue;
  final String? tooltip;

  /// Sliders centred on zero (-100..100) should not look "half full" at rest:
  /// the track is neutral and a tick marks the centre.
  Widget _maybeBipolar(BuildContext context, Widget slider) {
    if (!(min < 0 && max > 0)) return slider;
    return SliderTheme(
      data: SliderTheme.of(context).copyWith(
        activeTrackColor: AppColors.panelHighest,
        inactiveTrackColor: AppColors.panelHighest,
      ),
      child: Stack(
        alignment: Alignment.center,
        children: [
          const Positioned.fill(
            child: Center(
              child: SizedBox(
                width: 2,
                height: 10,
                child: ColoredBox(color: AppColors.outline),
              ),
            ),
          ),
          slider,
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final text = Theme.of(context).textTheme;
    Widget title = Text(
      label,
      style: text.bodyMedium,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
    );
    if (tooltip != null) title = Tooltip(message: tooltip, child: title);
    if (resetValue != null) {
      title = GestureDetector(
        onDoubleTap: () {
          onChanged(resetValue!);
          onChangeEnd(resetValue!);
        },
        child: title,
      );
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Row(
            children: [
              Expanded(
                child: Align(alignment: Alignment.centerLeft, child: title),
              ),
              const SizedBox(width: 8),
              Text(
                valueText,
                style: text.bodySmall?.copyWith(
                  color: AppColors.textMuted,
                  fontFeatures: const [FontFeature.tabularFigures()],
                ),
              ),
            ],
          ),
        ),
        SizedBox(
          height: 32,
          child: _maybeBipolar(
            context,
            Slider(
              value: value.clamp(min, max),
              min: min,
              max: max,
              label: label,
              semanticFormatterCallback: (_) => valueText,
              onChanged: onChanged,
              onChangeEnd: onChangeEnd,
            ),
          ),
        ),
      ],
    );
  }
}
